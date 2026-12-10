# frozen_string_literal: true

require "minitest/autorun"
require "pathname"
require "tmpdir"
require_relative "../ci/digitalocean_release_smoke"

class DigitalOceanReleaseSmokeTest < Minitest::Test
  CLUSTER_ID = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa"
  REPLACEMENT_ID = "bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb"

  class FakeHTTP
    def initialize(responses)
      @responses = responses
    end

    def start(_host, _port, **_options)
      yield self
    end

    def request(_request)
      response = Net::HTTPOK.new("1.1", "200", "OK")
      cluster = @responses.shift
      response.define_singleton_method(:body) { JSON.generate("kubernetes_cluster" => cluster) }
      response
    end
  end

  def smoke(responses = [])
    OPSd::DigitalOceanReleaseSmoke.new(token: "test-token", http_client: FakeHTTP.new(responses))
  end

  def cluster_change(actions)
    {
      "type" => "digitalocean_kubernetes_cluster",
      "change" => {
        "actions" => actions,
        "before" => { "auto_upgrade" => false },
        "after" => { "auto_upgrade" => true }
      }
    }
  end

  def state_file(root, id)
    path = root.join("state.json")
    path.write(JSON.generate("outputs" => { "cluster_id" => { "value" => id } }))
    path
  end

  def with_workspace
    Dir.mktmpdir { |directory| yield Pathname(directory) }
  end

  def test_updates_manifest_once
    with_workspace do |root|
      manifest = root.join("environment.yaml")
      manifest.write(YAML.dump("spec" => { "compute_groups" => [{ "config" => { "auto_upgrade" => false } }] }))

      smoke.update_manifest!(manifest)
      assert_equal true, YAML.load_file(manifest).dig("spec", "compute_groups", 0, "config", "auto_upgrade")
      assert_raises(RuntimeError) { smoke.update_manifest!(manifest) }
    end
  end

  def test_plan_requires_an_update_without_destruction
    assert_nil smoke.verify_plan!("resource_changes" => [cluster_change(["update"])])
    assert_raises(RuntimeError) { smoke.verify_plan!("resource_changes" => [cluster_change(["delete", "create"])]) }
    assert_raises(RuntimeError) { smoke.verify_plan!("resource_changes" => [cluster_change(["no-op"])]) }

    deleted = { "type" => "digitalocean_vpc", "change" => { "actions" => ["delete"] } }
    assert_raises(RuntimeError) { smoke.verify_plan!("resource_changes" => [cluster_change(["update"]), deleted]) }
  end

  def test_accepts_the_same_running_cluster_before_and_after_update
    responses = [false, true].map do |setting|
      { "id" => CLUSTER_ID, "status" => { "state" => "running" }, "auto_upgrade" => setting }
    end
    check = smoke(responses)
    with_workspace do |root|
      state = state_file(root, CLUSTER_ID)
      assert_nil check.verify_cluster!(state, auto_upgrade: false)
      assert_nil check.verify_cluster!(state, auto_upgrade: true)
    end
  end

  def test_rejects_a_replacement_cluster
    check = smoke([{ "id" => CLUSTER_ID, "status" => { "state" => "running" }, "auto_upgrade" => false }])
    with_workspace do |root|
      check.verify_cluster!(state_file(root, CLUSTER_ID), auto_upgrade: false)

      error = assert_raises(RuntimeError) { check.verify_cluster!(state_file(root, REPLACEMENT_ID), auto_upgrade: true) }
      assert_match(/did not preserve the cluster ID/, error.message)
    end
  end
end
