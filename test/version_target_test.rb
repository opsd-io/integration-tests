# frozen_string_literal: true

require "tempfile"
require "yaml"
require "minitest/autorun"

require_relative "../ci/lifecycle_stages"
require_relative "../ci/public_scenario_matrix"
require_relative "../ci/version_target"

class VersionTargetTest < Minitest::Test
  RESOLUTION = {
    "kubernetes" => { "latest" => "1.37.2-do.1", "previous" => "1.36.6-do.1" },
    "databases" => {
      "mysql" => { "latest" => "8.4", "previous" => nil },
      "postgres" => { "latest" => "18", "previous" => "17" }
    }
  }.freeze

  def test_full_lifecycle_only_changes_the_resource_targeted_by_each_stage
    config = YAML.load_file(File.expand_path("../ci/public-compatibility.yaml", __dir__))
    scenario = OPSd::PublicScenarioMatrix.expand(config).find { |entry| entry["id"] == "digitalocean-kubernetes-lifecycle" }
    stages = OPSd::LifecycleStages.build(scenario, RESOLUTION, execution_mode: "apply")
    assert_equal %w[foundation upgrade-kubernetes add-mysql add-postgres upgrade-postgres],
                 stages.first(5).map { |stage| stage.fetch("label") }

    manifest = {
      "spec" => {
        "compute_groups" => [{ "config" => { "kubernetes_version" => "initial" } }],
        "databases" => [{ "id" => "existing-postgres", "engine" => "postgres", "version" => "16" }]
      }
    }
    snapshots = [
      ["1.36.6-do.1", { "existing-postgres" => "16" }],
      ["1.37.2-do.1", { "existing-postgres" => "16" }],
      ["1.37.2-do.1", { "existing-postgres" => "16", "database-mysql" => "8.4" }],
      ["1.37.2-do.1", { "existing-postgres" => "16", "database-mysql" => "8.4", "database-postgres" => "17" }],
      ["1.37.2-do.1", { "existing-postgres" => "16", "database-mysql" => "8.4", "database-postgres" => "18" }]
    ]

    Tempfile.create(["manifest", ".yaml"]) do |file|
      File.write(file.path, YAML.dump(manifest))
      stages.first(5).zip(snapshots).each do |stage, (expected_kubernetes, expected_databases)|
        # The scenario runner calls `opsd add database` before applying the stage's version targets.
        if (operation = stage["operation"])
          command, args = operation
          manifest["spec"]["databases"] << { "id" => args.fetch(1), "engine" => command.last }
          File.write(file.path, YAML.dump(manifest))
        end
        OPSd::VersionTarget.apply!(
          file.path, RESOLUTION, kubernetes: stage["kubernetes_target"], database: stage["database_target"]
        )
        manifest = YAML.load_file(file.path)
        assert_equal expected_kubernetes, manifest.dig("spec", "compute_groups", 0, "config", "kubernetes_version")
        assert_equal expected_databases, manifest.dig("spec", "databases").to_h { |entry| entry.values_at("id", "version") }
      end
    end
  end

  def test_a_single_catalog_version_cannot_silently_remove_full_upgrade_coverage
    resolution = RESOLUTION.merge("kubernetes" => { "previous" => nil, "latest" => "1.37.2-do.1" })
    scenario = { "metadata" => { "version_upgrade" => { "kubernetes" => true } } }
    error = assert_raises(RuntimeError) { OPSd::LifecycleStages.build(scenario, resolution, execution_mode: "apply") }
    assert_match(/requires two distinct/, error.message)

    scenario["metadata"]["version_upgrade"]["kubernetes"] = false
    stages = OPSd::LifecycleStages.build(scenario, resolution, execution_mode: "apply")
    assert_equal ["foundation"], stages.map { |stage| stage["label"] }
  end

  def test_plan_and_short_profiles_keep_their_stage_shapes
    scenario = { "metadata" => { "release_smoke" => true, "version_upgrade" => { "kubernetes" => false } } }
    plan = OPSd::LifecycleStages.build(scenario, nil, execution_mode: "plan")
    assert_equal ["foundation"], plan.map { |stage| stage.fetch("label") }

    apply = OPSd::LifecycleStages.build(scenario, RESOLUTION, execution_mode: "apply")
    assert_equal %w[foundation update-cluster-in-place], apply.map { |stage| stage.fetch("label") }
    assert_equal "latest", apply.first["kubernetes_target"]
    assert_nil apply.last["kubernetes_target"]
  end
end
