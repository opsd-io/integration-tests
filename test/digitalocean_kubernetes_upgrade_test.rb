# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require_relative "../ci/digitalocean_kubernetes_upgrade"

class DigitalOceanKubernetesUpgradeTest < Minitest::Test
  ID = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa"
  PATH = "/v2/kubernetes/clusters/#{ID}"
  SOURCE = "1.36.6-do.2"
  TARGET = "1.37.2-do.2"
  Response = Data.define(:code, :body)

  def setup
    @requests = []
    @responses = []
    @delays = []
    state = StringIO.new(JSON.generate(outputs: { cluster_id: { value: ID } }))
    @check = OPSd::DigitalOceanKubernetesUpgrade.new(
      token: "secret", state_path: state, catalog_target: TARGET, http_client: self
    )
    delays = @delays
    @check.define_singleton_method(:sleep) { |delay| delays << delay }
  end

  def start(host, port, use_ssl:, **)
    assert_equal ["api.digitalocean.com", 443, true], [host, port, use_ssl]
    yield self
  end

  def request(req)
    assert_equal "GET", req.method
    assert_equal "Bearer secret", req["Authorization"]
    @requests << req.path
    payload = @responses.shift || flunk("Unexpected API call")
    raise payload if payload.is_a?(Exception)
    return Response.new(payload.to_s, "private response") if payload.is_a?(Integer)

    Response.new("200", JSON.generate(payload))
  end

  def cluster(version = SOURCE, state: "running", id: ID)
    { kubernetes_cluster: { id:, version:, status: { state: } } }
  end

  def upgrades(*versions)
    { available_upgrade_versions: versions.map { |slug| { slug: } } }
  end

  def plan(source: SOURCE, target: TARGET, id: ID, actions: ["update"])
    { "resource_changes" => [{
      "address" => "module.kubernetes.digitalocean_kubernetes_cluster.this",
      "type" => "digitalocean_kubernetes_cluster", "mode" => "managed",
      "change" => { "actions" => actions, "before" => { "id" => id, "version" => source },
                    "after" => { "id" => id, "version" => target } }
    }] }
  end

  def test_valid_path_requires_an_in_place_update_and_two_reads
    @responses = [cluster, upgrades(TARGET)] * 2
    output, = capture_io do
      assert_equal TARGET, @check.select!
      @check.verify_plan!(plan)
    end
    assert_equal [PATH, "#{PATH}/upgrades"] * 2, @requests
    assert_includes output, "#{SOURCE} -> #{TARGET}"
    refute_includes output, ID
    assert_empty @delays
  end

  def test_catalog_changes_during_provisioning
    source = "1.36.6-do.3"
    target = "1.37.2-do.10"
    @responses = [cluster(source), upgrades("1.36.7-do.0", target, "1.37.2-do.9", "1.38.1-do.0")] * 2
    capture_io do
      assert_equal target, @check.select!
      @check.verify_plan!(plan(source:, target:))
    end
  end

  def test_changing_source_or_target_invalidates_the_plan
    [[cluster, upgrades("1.37.2-do.3")], [cluster("1.36.6-do.3"), upgrades(TARGET)]].each do |changed|
      @responses = [cluster, upgrades(TARGET), *changed]
      capture_io { @check.select! }
      assert_raises(OPSd::DigitalOceanKubernetesUpgrade::Changed) { @check.verify_plan!(plan) }
    end
  end

  def test_rejects_wrong_cluster_version_and_actions
    capture_io do
      [plan(id: "other"), plan(source: "1.36.6-do.1"), plan(target: "1.37.2-do.3"),
       plan(actions: ["delete", "create"]), plan(actions: ["no-op"])].each do |invalid|
        @responses = [cluster, upgrades(TARGET)] * 2
        @check.select!
        error = assert_raises(RuntimeError) { @check.verify_plan!(invalid) }
        assert_match(/in-place/, error.message)
      end
    end
  end

  def test_no_path_never_silently_skips_the_upgrade
    [{ available_upgrade_versions: nil }, upgrades, upgrades("1.36.7-do.1", "1.38.1-do.1"),
     upgrades(TARGET, "1.37.1-do.1", "1.37.2-do.4 secret")].each do |response|
      @responses = [cluster(TARGET), response] * 4
      @delays.clear
      capture_io do
        error = assert_raises(RuntimeError) { @check.select! }
        assert_match(/No supported DOKS upgrade/, error.message)
        refute_includes error.message, "secret"
      end
      assert_equal [2, 4, 8], @delays
      assert_empty @responses
    end
  end

  def test_waits_for_cluster_and_transient_reads
    @responses = [cluster(state: "provisioning"), Net::ReadTimeout.new, cluster, 429, cluster, upgrades(TARGET)]
    capture_io { assert_equal TARGET, @check.select! }
    assert_equal [2, 4, 8], @delays
    assert_equal [PATH, PATH, PATH, "#{PATH}/upgrades", PATH, "#{PATH}/upgrades"], @requests
  end

  def test_missing_target_can_become_available
    @responses = [cluster, upgrades, cluster, upgrades(TARGET)]
    capture_io { assert_equal TARGET, @check.select! }
    assert_equal [2], @delays
  end

  def test_rejects_authentication_errors_and_untrusted_responses_without_logging_payloads
    [[403], [cluster, 401], [cluster(id: "other")], [cluster("secret")], [cluster, {}]].each do |responses|
      @responses = responses
      error = assert_raises(RuntimeError) { @check.select! }
      refute_match(/secret|private response|#{ID}/, error.message)
      assert_empty @delays
    end
  end

  def test_invalid_json_does_not_expose_the_response_in_the_exception_chain
    @responses = [JSON::ParserError.new("private response")]
    error = assert_raises(RuntimeError) { @check.select! }
    refute_includes error.full_message, "private response"
    assert_empty @delays
  end

  def test_invalid_state_never_reaches_the_api
    state = StringIO.new(JSON.generate(outputs: { cluster_id: { value: "../secret" } }))
    assert_raises(RuntimeError) do
      OPSd::DigitalOceanKubernetesUpgrade.new(token: "secret", state_path: state, catalog_target: TARGET, http_client: self)
    end
    assert_empty @requests
  end
end
