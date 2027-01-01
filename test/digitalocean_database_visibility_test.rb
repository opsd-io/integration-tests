# frozen_string_literal: true

require "minitest/autorun"
require "pathname"
require "tmpdir"
require_relative "../ci/digitalocean_database_visibility"
require_relative "../ci/lifecycle_plan"

class DigitalOceanDatabaseVisibilityTest < Minitest::Test
  CLUSTER = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa"
  DATABASE = "module.mysql.digitalocean_database_db.app[0]"
  USER = 'module.mysql.digitalocean_database_user.app["service"]'
  DB_API = "/v2/databases/#{CLUSTER}/dbs/app%20db"
  USER_API = "/v2/databases/#{CLUSTER}/users/app%2Fuser"

  class FakeHTTP
    attr_reader :paths

    def initialize(responses)
      @responses = responses
      @paths = []
    end

    def start(host, port, use_ssl:, **)
      raise "Unexpected endpoint" unless host == "api.digitalocean.com" && port == 443 && use_ssl

      yield self
    end

    def request(request)
      raise "Unexpected HTTP method" unless request.is_a?(Net::HTTP::Get)

      @paths << request.path
      Struct.new(:code).new(@responses.fetch(request.path).shift&.to_s || raise("Missing fake response"))
    end
  end

  def resource(address, type, *actions)
    { "address" => address, "mode" => "managed", "type" => type, "change" => { "actions" => actions } }
  end

  def with_state
    resources = [["digitalocean_database_db", 0, "app db"], ["digitalocean_database_user", "service", "app/user"]].map do |type, index, name|
      { "module" => "module.mysql", "mode" => "managed", "type" => type, "name" => "app",
        "instances" => [{ "index_key" => index, "attributes" => { "cluster_id" => CLUSTER, "name" => name } }] }
    end
    Dir.mktmpdir do |directory|
      state = Pathname(directory).join("state.json")
      state.write(JSON.generate("resources" => resources))
      yield state
    end
  end

  def test_waits_for_exact_created_database_and_user
    http = FakeHTTP.new(DB_API => [404, 200], USER_API => [200])
    visibility = OPSd::DigitalOceanDatabaseVisibility.new(token: "fake", http_client: http, poll_interval: 0)
    plan = { "resource_changes" => [
      resource(DATABASE, "digitalocean_database_db", "create"),
      resource(USER, "digitalocean_database_user", "create")
    ] }

    with_state { |state| assert_output(/Verified API visibility for 2/) { visibility.verify_created!(plan, state) } }
    assert_equal [DB_API, USER_API, DB_API], http.paths
  end

  def test_permission_errors_fail_immediately
    http = FakeHTTP.new(DB_API => [403])
    visibility = OPSd::DigitalOceanDatabaseVisibility.new(token: "fake", http_client: http)
    plan = { "resource_changes" => [resource(DATABASE, "digitalocean_database_db", "create")] }

    with_state do |state|
      error = assert_raises(RuntimeError) { visibility.verify_created!(plan, state) }
      assert_includes error.message, "HTTP 403"
    end
    assert_equal [DB_API], http.paths
  end

  def test_missing_database_times_out_with_a_redacted_status
    http = FakeHTTP.new(DB_API => [404])
    visibility = OPSd::DigitalOceanDatabaseVisibility.new(token: "fake", http_client: http, timeout: 0)
    plan = { "resource_changes" => [resource(DATABASE, "digitalocean_database_db", "create")] }

    with_state do |state|
      error = assert_raises(RuntimeError) { visibility.verify_created!(plan, state) }
      assert_match(/Timed out.*HTTP 404/, error.message)
      refute_includes error.message, CLUSTER
    end
    assert_equal [DB_API], http.paths
  end

  def with_created_resources(database:, user:)
    @http = FakeHTTP.new(DB_API => [200, *database], USER_API => [200, *user])
    @visibility = OPSd::DigitalOceanDatabaseVisibility.new(token: "fake", http_client: @http)
    @created = [resource(DATABASE, "digitalocean_database_db", "create"),
                resource(USER, "digitalocean_database_user", "create")]
    @missing = { "resource_drift" => [resource(DATABASE, "digitalocean_database_db", "delete"),
                                      resource(USER, "digitalocean_database_user", "delete")],
                 "resource_changes" => @created }
    @delays = []
    @applied = []
    with_state do |state|
      @state = state
      @saved = state.dirname.join("lifecycle.plan")
      capture_io { @visibility.verify_created!({ "resource_changes" => @created }, state) }
      OPSd::LifecyclePlan.stub(:sleep, ->(delay) { @delays << delay }) { yield }
    end
  end

  def run_stage(*plans, doks_upgrade: nil)
    capture_io do
      plan = OPSd::LifecyclePlan.prepare!(
        @saved, database_visibility: @visibility, state_path: @state, removed_modules: [], doks_upgrade:
      ) do
        refute_predicate @saved, :exist?, "Rejected plan survived until the next refresh"
        next_plan = plans.shift || flunk("Unexpected plan attempt")
        @saved.write(JSON.generate(next_plan))
        next_plan
      end
      assert_equal plan, JSON.parse(@saved.read)
      @applied << plan
    end.last
  end

  def doks_change(action, before:, after:)
    item = resource("module.kubernetes.digitalocean_kubernetes_cluster.this",
                    "digitalocean_kubernetes_cluster", action)
    item["change"].merge!("before" => before, "after" => after)
    item
  end

  def cluster(status = "running")
    { "id" => "bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb", "version" => "1.32.2-do.0", "status" => status }
  end

  def applied_upgrade
    change = doks_change("update", before: cluster.merge("version" => "1.31.0-do.0"), after: cluster)
    OPSd::LifecyclePlan::DoksUpgrade.from_plan("resource_changes" => [change])
  end

  def with_status(plan, from: "running", to: "upgrading")
    drift = doks_change("update", before: cluster(from), after: cluster(to))
    unchanged = doks_change("no-op", before: cluster(to), after: cluster(to))
    plan.merge("resource_drift" => [drift, *plan["resource_drift"]],
               "resource_changes" => [unchanged, *plan["resource_changes"]])
  end

  def test_missing_database_during_an_applied_doks_upgrade_requires_a_fresh_plan
    with_created_resources(database: [404, 200], user: [200, 200]) do
      fresh = with_status({ "resource_changes" => @created.map { |r| resource(r["address"], r["type"], "no-op") } })
      diagnostics = run_stage(with_status(@missing), fresh, doks_upgrade: applied_upgrade)
      assert_equal [fresh], @applied
      assert_equal [2, 4], @delays
      assert_equal [DB_API, USER_API] * 3, @http.paths
      assert_includes diagnostics, "HTTP 404"
    end
  end

  def test_finishing_upgrade_during_refresh_is_also_status_only
    with_created_resources(database: [200], user: [200]) do
      databases = @created.map { |r| resource(r["address"], r["type"], "no-op") }
      fresh = with_status({ "resource_changes" => databases }, from: "upgrading", to: "running")
      unchanged = doks_change("no-op", before: cluster("upgrading"), after: cluster("upgrading"))
      initial = @missing.merge("resource_changes" => [unchanged, *@created])
      run_stage(initial, fresh, doks_upgrade: applied_upgrade)
      assert_equal [fresh], @applied
      assert_equal [2], @delays
    end
  end

  def test_partial_refresh_during_upgrade_keeps_both_resources_under_watch
    with_created_resources(database: [200, 200], user: [200, 200]) do
      database, user = @created.map { |r| resource(r["address"], r["type"], "no-op") }
      partial = with_status({
        "resource_drift" => [@missing["resource_drift"].last],
        "resource_changes" => [database, @created.last]
      })
      settled = doks_change("no-op", before: cluster, after: cluster)
      fresh = { "resource_changes" => [settled, database, user] }

      run_stage(with_status(@missing), partial, fresh, doks_upgrade: applied_upgrade)
      assert_equal [DB_API, USER_API] * 3, @http.paths
      assert_equal [2, 4], @delays
      assert_equal [fresh], @applied
    end
  end

  def test_status_change_without_an_applied_upgrade_is_unrelated
    with_created_resources(database: [], user: []) do
      assert_raises(OPSd::LifecyclePlan::MissingResources) { run_stage(with_status(@missing)) }
      assert_empty @delays
      assert_empty @applied
    end
  end

  def test_upgrade_must_be_an_in_place_version_change_on_one_cluster
    unchanged = doks_change("update", before: cluster, after: cluster("upgrading"))
    replaced = doks_change("update", before: cluster, after: cluster.merge("id" => "other", "version" => "next"))
    created = doks_change("create", before: nil, after: cluster)
    [[], [unchanged], [created], [replaced], [unchanged, created]].each do |changes|
      assert_nil OPSd::LifecyclePlan::DoksUpgrade.from_plan("resource_changes" => changes)
    end
  end

  def test_unrelated_cluster_drift_never_starts_database_recovery
    with_created_resources(database: [], user: []) do
      changes = [
        ->(item) { item["address"] = "module.another.digitalocean_kubernetes_cluster.this" },
        ->(item) { item["change"]["after"]["name"] = "changed" },
        ->(item) { item["change"]["after"]["version"] = "other" },
        ->(item) { item["change"]["after"]["status"] = "error" },
        ->(item) { item["change"]["before"]["id"] = item["change"]["after"]["id"] = "other" }
      ]
      changes.each do |mutate|
        candidate = with_status(@missing)
        mutate.call(candidate["resource_drift"].first)
        assert_raises(OPSd::LifecyclePlan::MissingResources) { run_stage(candidate, doks_upgrade: applied_upgrade) }
        refute_predicate @saved, :exist?
      end
      assert_equal [DB_API, USER_API], @http.paths
      assert_empty @applied
    end
  end

  def test_recovery_requires_a_matching_cluster_in_the_proposed_changes
    with_created_resources(database: [], user: []) do
      missing = with_status(@missing)
      [nil, cluster.merge("id" => "different"), cluster.merge("version" => "previous")].each do |other|
        changes = @created.dup
        changes << doks_change("no-op", before: other, after: other) if other
        error = assert_raises(RuntimeError) do
          run_stage(missing.merge("resource_changes" => changes), doks_upgrade: applied_upgrade)
        end
        assert_match(/remain unchanged/, error.message)
      end
      assert_empty @delays
      assert_empty @applied
    end
  end

  def test_recovery_rejects_another_cluster_write_even_if_drift_disappears
    with_created_resources(database: [200], user: [200]) do
      update = doks_change("update", before: cluster, after: cluster.merge("name" => "changed"))
      error = assert_raises(RuntimeError) do
        run_stage(with_status(@missing), { "resource_changes" => [update] }, doks_upgrade: applied_upgrade)
      end
      assert_match(/remain unchanged/, error.message)
      assert_equal [2], @delays
      assert_empty @applied
    end
  end

  def test_ongoing_upgrade_does_not_hide_unsafe_replans
    [resource(DATABASE, "digitalocean_database_db", "create"),
     resource("module.other.db", "digitalocean_database_cluster", "delete", "create")].each do |change|
      with_created_resources(database: [200], user: [200]) do
        fresh = with_status({ "resource_changes" => [change] })
        assert_raises(RuntimeError) { run_stage(with_status(@missing), fresh, doks_upgrade: applied_upgrade) }
        assert_empty @applied
      end
    end
  end

  def test_partial_visibility_requires_a_fresh_plan_and_rechecks_both_identities
    with_created_resources(database: [404, 200], user: [200, 200]) do
      safe = { "resource_changes" => [resource("module.postgres.db", "digitalocean_database_db", "create")] }
      diagnostics = run_stage(@missing, safe)
      assert_equal [safe], @applied
      assert_equal [2, 4], @delays
      assert_equal [DB_API, USER_API] * 3, @http.paths
      assert_includes diagnostics, "attempt 1: #{DATABASE} returned HTTP 404"
      assert_includes diagnostics, "attempt 2"
      assert_includes diagnostics, "HTTP 200"
      [CLUSTER, "app/user", "service", "fake"].each { |value| refute_includes diagnostics, value }
    end
  end

  def test_api_visibility_does_not_override_a_refresh_removal
    with_created_resources(database: [200] * 4, user: [200] * 4) do
      error = assert_raises(RuntimeError) { run_stage(*([@missing] * 5)) }
      assert_match(/after 4 attempts/, error.message)
      assert_equal [2, 4, 8, 16], @delays
      assert_empty @applied
      refute_predicate @saved, :exist?
    end
  end

  def test_persistent_absence_exhausts_the_budget_without_another_plan
    with_created_resources(database: [404, 429, 503, 404], user: [200] * 4) do
      assert_raises(RuntimeError) { run_stage(@missing) }
      assert_equal [2, 4, 8, 16], @delays
      assert_empty @applied
    end
  end

  def test_forbidden_read_stops_immediately
    with_created_resources(database: [403], user: []) do
      error = assert_raises(RuntimeError) { run_stage(@missing) }
      assert_match(/HTTP 403/, error.message)
      assert_equal [2], @delays
      assert_empty @applied
    end
  end

  def test_elapsed_time_limits_retries_even_with_attempts_left
    with_created_resources(database: [200], user: [200]) do
      # Simulate a slow provider refresh that finishes beyond the shared deadline.
      clock = -> { @saved.exist? && !@delays.empty? ? 46 : 0 }
      OPSd::LifecyclePlan.stub(:monotonic_time, clock) do
        error = assert_raises(RuntimeError) { run_stage(@missing, {}) }
        assert_match(/timed out/, error.message)
      end
      assert_empty @applied
    end
  end

  def test_changed_identity_or_older_resource_is_ineligible
    with_created_resources(database: [], user: []) do
      original = @state.read
      @state.write(original.sub(CLUSTER, "bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb"))
      assert_raises(OPSd::LifecyclePlan::MissingResources) { run_stage(@missing) }
      @state.write(original)
      @visibility.verify_created!({}, @state)
      assert_raises(OPSd::LifecyclePlan::MissingResources) { run_stage(@missing) }
      assert_empty @delays
      assert_empty @applied
    end
  end

  def test_changed_database_user_name_is_not_treated_as_the_same_resource
    with_created_resources(database: [200], user: [200]) do
      original = @state.read
      @state.write(original.sub("app/user", "different-user"))

      assert_raises(OPSd::LifecyclePlan::MissingResources) { run_stage(@missing) }
      assert_equal [DB_API, USER_API], @http.paths
      assert_empty @delays
      assert_empty @applied
      refute_predicate @saved, :exist?
    end
  end

  def test_unrelated_drift_or_unsafe_change_blocks_retry
    with_created_resources(database: [], user: []) do
      other = resource("module.other.cluster", "digitalocean_database_cluster", "delete")
      update = resource("module.other.cluster", "digitalocean_database_cluster", "update")
      [other, update].each do |drift|
        error = assert_raises(OPSd::LifecyclePlan::MissingResources) do
          run_stage(@missing.merge("resource_drift" => @missing["resource_drift"] + [drift]))
        end
        refute_includes error.message, "service"
      end
      assert_raises(RuntimeError) { run_stage(@missing.merge("resource_changes" => [other])) }
      assert_empty @delays
      assert_empty @applied
    end
  end

  def test_clean_plan_passes_without_database_requests
    with_created_resources(database: [], user: []) do
      clean = { "resource_changes" => [resource(DATABASE, "digitalocean_database_db", "no-op")] }
      run_stage(clean)
      assert_equal [clean], @applied
      assert_equal [DB_API, USER_API], @http.paths
      assert_empty @delays
    end
  end

  def test_replanned_changes_must_pass_all_guards
    replacement = resource("module.other.cluster", "digitalocean_database_cluster", "delete", "create")
    update = resource("module.other.cluster", "digitalocean_database_cluster", "update")
    [{ "resource_changes" => [replacement] }, { "complete" => false }, { "errored" => true },
     { "resource_drift" => [update] },
     { "resource_changes" => [resource(DATABASE, "digitalocean_database_db", "create")] }].each do |unsafe|
      with_created_resources(database: [200], user: [200]) do
        assert_raises(RuntimeError) { run_stage(@missing, unsafe) }
        assert_equal [2], @delays
        assert_empty @applied
      end
    end
  end
end
