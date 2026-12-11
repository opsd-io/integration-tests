# frozen_string_literal: true

require "minitest/autorun"
require_relative "../ci/lifecycle_plan"

class LifecyclePlanTest < Minitest::Test
  DOKS = "module.kubernetes.digitalocean_kubernetes_cluster.this"
  MYSQL = "module.mysql.module.cluster.digitalocean_database_cluster.this"
  MYSQL_USER = "module.mysql.digitalocean_database_user.app[0]"
  POSTGRES = "module.postgres.module.cluster.digitalocean_database_cluster.this"

  def change(address, *actions, mode: "managed")
    { "address" => address, "mode" => mode, "change" => { "actions" => actions } }
  end

  def verify(changes, removed_modules: [], drift: [])
    OPSd::LifecyclePlan.verify!({ "resource_changes" => changes, "resource_drift" => drift }, removed_modules:)
  end

  def test_allows_provisioning_updates_and_expected_local_wait_replacement
    assert_nil verify([
      change(DOKS, "update"),
      change(POSTGRES, "create"),
      change(OPSd::LifecyclePlan::PROJECT_WAIT_ADDRESS, "delete", "create")
    ])
    assert_nil verify([change("data.digitalocean_kubernetes_versions.available", "read", mode: "data")])
  end

  def test_blocks_doks_replacement_even_when_another_module_is_being_removed
    %w[create delete].permutation.each do |actions|
      error = assert_raises(RuntimeError) { verify([change(DOKS, *actions)], removed_modules: ["mysql"]) }
      assert_includes error.message, DOKS
    end
  end

  def test_only_allows_pure_deletion_inside_the_expected_removed_module
    assert_nil verify([change(MYSQL, "delete"), change(MYSQL_USER, "delete")], removed_modules: ["mysql"])
    assert_nil verify([change(MYSQL.sub("module.mysql.", "module.mysql_2."), "delete")], removed_modules: ["mysql"])
    assert_raises(RuntimeError) { verify([change(MYSQL, "delete", "create")], removed_modules: ["mysql"]) }
    assert_raises(RuntimeError) { verify([change(MYSQL_USER, "forget")], removed_modules: ["mysql"]) }
    assert_raises(RuntimeError) { verify([change(POSTGRES, "delete")], removed_modules: ["mysql"]) }
    assert_raises(RuntimeError) { verify([change(MYSQL.sub("module.mysql.", "module.mysql_replica."), "delete")], removed_modules: ["mysql"]) }
    assert_raises(RuntimeError) { verify([change(OPSd::LifecyclePlan::PROJECT_WAIT_ADDRESS, "delete")]) }
  end

  def test_drift_that_would_recreate_an_existing_mysql_user_stops_the_plan
    error = assert_raises(RuntimeError) do
      verify([change(MYSQL_USER, "create")], drift: [change(MYSQL_USER, "delete")])
    end
    assert_includes error.message, "Refresh reported previously managed resources missing: #{MYSQL_USER}"
  end

  def test_rejects_an_incomplete_or_errored_plan
    [{ "complete" => false }, { "errored" => true }].each do |plan|
      assert_raises(RuntimeError) { OPSd::LifecyclePlan.verify!(plan, removed_modules: []) }
    end
  end
end
