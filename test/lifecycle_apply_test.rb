# frozen_string_literal: true

require "minitest/autorun"
require "pathname"
require "tmpdir"
require_relative "../ci/lifecycle_apply"
require_relative "../ci/lifecycle_plan"

class LifecycleApplyTest < Minitest::Test
  CONTENTION = <<~ERROR
    ╷
    │ \e[31mError: \e[0mError creating Kubernetes cluster: POST https://api.digitalocean.com/v2/kubernetes/clusters: 422
    │ creating vpc pod subnet overlay: creating VPC overlay: rpc error: code = ResourceExhausted
    │ desc = overlay create contention, retry later
    ╵
  ERROR
  Status = Struct.new(:success?, :exitstatus)
  Audit = Struct.new(:snapshots) do
    def capture(path)
      snapshots << path.read if path.file?
    end
  end

  def setup
    @dir = Pathname(Dir.mktmpdir)
    @state = @dir.join("state")
    @saved = @dir.join("plan")
    @audit = Audit.new([])
    @sleeps = []
    @applied = []
    @resources = [{ "type" => "digitalocean_vpc", "mode" => "managed",
                    "instances" => [{ "attributes" => { "id" => "vpc-1" } }] }]
    @state.write(JSON.generate("resources" => @resources))
  end

  def teardown
    @dir.rmtree
  end

  def plan(vpc: "vpc-1", cluster: ["create"])
    { "resource_changes" => [
      { "type" => "digitalocean_vpc", "mode" => "managed",
        "change" => { "actions" => ["no-op"], "before" => { "id" => vpc } } },
      { "type" => "digitalocean_kubernetes_cluster", "mode" => "managed",
        "address" => "module.kubernetes.digitalocean_kubernetes_cluster.this",
        "change" => { "actions" => cluster } }
    ] }
  end

  def apply(errors:, enabled: true, plans: [plan, plan, plan], tool: "tofu")
    executor = lambda do |_env, command, directory|
      assert_equal @dir, directory
      assert_equal [tool, "apply", "-input=false", "-lock=false", @saved.to_s], command
      @applied << @saved.read
      error = errors.shift
      OPSd::CommandRunner::Result.new(status: Status.new(!error, error ? 1 : 0), output: error || "")
    end
    runner = OPSd::CommandRunner.new(executor:)
    start = @applied.size
    result = nil
    capture_io do
      OPSd::LifecycleApply.stub(:sleep, ->(seconds) { @sleeps << seconds }) do
        result = OPSd::LifecycleApply.run!(
          {}, tool, chdir: @dir, saved_plan: @saved, state_path: @state,
          teardown_audit: @audit, runner:, retry_overlay: enabled
        ) do
          refute @saved.exist?, "Never reuse a partially applied plan"
          OPSd::LifecyclePlan.prepare!(@saved, removed_modules: [], database_visibility: nil, state_path: @state) do
            @saved.write("plan-#{@applied.size + 1}")
            plans.fetch(@applied.size - start)
          end
        end
      end
    end
    result
  end

  def test_contention_captures_partial_state_and_replans
    replacement = plan
    assert_same replacement, apply(errors: [CONTENTION], plans: [plan, replacement])
    assert_equal %w[plan-1 plan-2], @applied
    assert_equal [@state.read], @audit.snapshots
    assert_includes 10..15, @sleeps.fetch(0)
  end

  def test_terraform_can_recover_on_the_last_attempt
    diagnostic = CONTENTION.gsub(/\e\[[0-9;]*m/, "").delete("╷╵│").gsub(/\s+/, " ").strip
    apply(errors: [diagnostic, diagnostic], tool: "terraform")
    assert_equal %w[plan-1 plan-2 plan-3], @applied
    assert_equal 2, @sleeps.size
    assert_equal 2, @audit.snapshots.size
  end

  def test_exhaustion_preserves_failure_and_bounds_the_wait
    error = assert_raises(OPSd::CommandRunner::Failure) do
      apply(errors: [CONTENTION] * 3, tool: "terraform")
    end
    refute_includes error.message, "ResourceExhausted"
    assert_equal %w[plan-1 plan-2 plan-3], @applied
    assert_equal 2, @sleeps.size
    assert_includes 20..25, @sleeps.last
  end

  def test_no_retry_for_serial_or_other_stages
    assert_raises(OPSd::CommandRunner::Failure) { apply(errors: [CONTENTION], enabled: false) }
    assert_equal 1, @applied.size
    assert_empty @sleeps
  end

  def test_only_the_specific_provider_rejection_can_retry
    [CONTENTION.sub("422", "503"), CONTENTION.sub("overlay create contention", "CIDR overlaps"),
     CONTENTION.sub("kubernetes/clusters", "databases"), CONTENTION + "Error: separate failure\n",
     "422 database name unavailable", "timeout"].each do |error|
      @saved.delete if @saved.exist?
      assert_raises(OPSd::CommandRunner::Failure) { apply(errors: [error]) }
    end
    assert_empty @sleeps
    assert_empty @audit.snapshots
  end

  def test_refuses_a_second_apply_when_state_is_missing_or_already_has_a_cluster
    @state.delete
    assert_raises(OPSd::CommandRunner::Failure) { apply(errors: [CONTENTION]) }
    @resources << { "mode" => "managed", "type" => "digitalocean_kubernetes_cluster", "instances" => [{}] }
    @state.write(JSON.generate("resources" => @resources))
    assert_raises(OPSd::CommandRunner::Failure) { apply(errors: [CONTENTION]) }
    assert_empty @sleeps
  end

  def test_unexpected_cluster_update_prevents_second_apply
    error = assert_raises(RuntimeError) { apply(errors: [CONTENTION], plans: [plan, plan(cluster: ["update"])]) }
    assert_match(/pending cluster creation/, error.message)
    assert_equal ["plan-1"], @applied
  end

  def test_changed_vpc_prevents_second_apply
    error = assert_raises(RuntimeError) { apply(errors: [CONTENTION], plans: [plan, plan(vpc: "other")]) }
    assert_match(/original VPC/, error.message)
    assert_equal ["plan-1"], @applied
  end

  def test_replan_must_pass_the_normal_safety_checks
    error = assert_raises(RuntimeError) do
      apply(errors: [CONTENTION], plans: [plan, plan(cluster: %w[delete create])])
    end
    assert_match(/remove or replace/, error.message)
    assert_equal ["plan-1"], @applied
  end
end
