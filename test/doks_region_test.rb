# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require_relative "../ci/doks_region"

class DoksRegionTest < Minitest::Test
  SIZE = "s-2vcpu-4gb"
  SCENARIO = { "metadata" => { "doks_node_size" => SIZE } }.freeze

  def test_selection_only_affects_doks_apply
    %w[ams3 fra1 lon1].each do |region|
      assert_equal region, OPSd::DoksRegion.profile_region("apply", SCENARIO, region)
    end
    assert_equal "fra1", OPSd::DoksRegion.profile_region("plan", SCENARIO, "ams3")
    assert_equal "fra1", OPSd::DoksRegion.profile_region("apply", {}, "ams3")
    assert_equal "fra1", OPSd::DoksRegion.profile_region("apply", SCENARIO, nil)
    assert_raises(RuntimeError) { OPSd::DoksRegion.profile_region("apply", SCENARIO, "ams3\nfra1") }
  end

  def test_manifest_must_match_the_preflight
    group = { "profile" => SIZE }
    manifest = { "metadata" => { "region" => "ams3" }, "spec" => { "compute_groups" => [group] } }
    OPSd::DoksRegion.verify!(manifest, "ams3", SIZE)
    assert_raises(RuntimeError) { OPSd::DoksRegion.verify!(manifest, "fra1", SIZE) }
    group["config"] = { "node_size" => "s-4vcpu-8gb" }
    assert_raises(RuntimeError) { OPSd::DoksRegion.verify!(manifest, "ams3", SIZE) }
  end

  def test_only_cloud_lifecycle_jobs_advertise_the_worker_size
    full = matrix("apply")
    assert_equal %w[terraform tofu], full.map { |job| job.fetch("iac_tool") }.sort
    assert_equal [SIZE, SIZE], full.map { |job| job.fetch("doks_node_size") }
    assert_equal [SIZE], matrix("apply", "ci/cli-release-compatibility.yaml").map { |job| job.fetch("doks_node_size") }
    refute matrix("plan").any? { |job| job.key?("doks_node_size") }
  end

  private

  def matrix(mode, file = "ci/public-compatibility.yaml")
    env = { "GITHUB_SHA" => "a" * 40, "OPSD_EXECUTION_MODE" => mode, "COMPATIBILITY_FILE" => file,
            "OPSD_PRIVATE_GITOPS" => "false", "OPSD_CLI_REF" => "a" * 40, "OPSD_MODULES_REF" => "b" * 40 }
    out, status = Open3.capture2e(env, RbConfig.ruby, "scripts/generate_matrix.rb", chdir: File.expand_path("..", __dir__))
    assert status.success?, out
    JSON.parse(out.delete_prefix("matrix=")).fetch("include")
  end
end
