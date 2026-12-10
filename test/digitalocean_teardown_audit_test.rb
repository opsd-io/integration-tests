# frozen_string_literal: true

require "minitest/autorun"
require "pathname"
require "stringio"
require "tmpdir"

require_relative "../ci/digitalocean_teardown_audit"

class DigitalOceanTeardownAuditTest < Minitest::Test
  CLUSTER = "/v2/kubernetes/clusters/cluster-1"
  ASSOCIATED = "#{CLUSTER}/destroy_with_associated_resources"

  def test_audits_ids_from_all_stages_and_cluster_owned_resources
    with_state do |file|
      audit = FakeAudit.new
      file.write(JSON.generate("resources" => [
        resource("digitalocean_kubernetes_cluster", "cluster-1"),
        resource("digitalocean_database_cluster", "db-1"),
        resource("digitalocean_vpc", "unrelated", mode: "data"),
        resource("digitalocean_reserved_ip", "203.0.113.1", ip_address: "203.0.113.1")
      ]))
      audit.responses[CLUSTER] = response("200", "kubernetes_cluster" => { "node_pools" => [{ "nodes" => [{ "droplet_id" => "123" }] }] })
      audit.responses[ASSOCIATED] = response("200", "load_balancers" => [{ "id" => "lb-1" }],
                                            "volumes" => [{ "id" => "disk-1" }], "volume_snapshots" => [{ "id" => "snap-1" }])
      audit.capture(file)
      file.write(JSON.generate("resources" => [resource("digitalocean_project", "project-1")]))
      audit.capture(file)
      audit.responses.clear
      audit.requests.clear

      stdout, = capture_io { audit.verify! }
      assert_includes stdout, "removal of 8"
      assert_equal [
        CLUSTER, "/v2/databases/db-1", "/v2/reserved_ips/203.0.113.1", "/v2/droplets/123",
        "/v2/load_balancers/lb-1", "/v2/volumes/disk-1", "/v2/snapshots/snap-1", "/v2/projects/project-1"
      ], audit.requests
    end
  end

  def test_fails_when_a_tracked_resource_is_still_present
    with_state do |file|
      audit = FakeAudit.new(timeout: 0)
      file.write(JSON.generate("resources" => [resource("digitalocean_volume", "retained-disk")]))
      audit.capture(file)
      audit.responses["/v2/volumes/retained-disk"] = response("200")

      error = assert_raises(RuntimeError) { audit.verify! }
      assert_includes error.message, "/v2/volumes/retained-disk"
    end
  end

  def test_reports_inventory_errors_without_exposing_state
    with_state do |file|
      audit = FakeAudit.new
      file.write("sensitive malformed state")
      audit.capture(file)

      error = assert_raises(RuntimeError) { audit.verify! }
      assert_includes error.message, "Unable to read local provisioning state"
      refute_includes error.message, "sensitive"
    end
  end

  def test_waits_until_the_provider_confirms_deletion
    with_state do |file|
      audit = FakeAudit.new
      path = "/v2/volumes/disk-1"
      file.write(JSON.generate("resources" => [resource("digitalocean_volume", "disk-1")]))
      audit.capture(file)
      audit.responses[path] = [response("200"), response("404")]

      capture_io { audit.verify! }
      assert_equal [path, path], audit.requests
    end
  end

  private

  def with_state
    Dir.mktmpdir { |directory| yield Pathname(directory).join("test.tfstate") }
  end

  def resource(type, id, mode: "managed", **attributes)
    { type:, mode:, instances: [{ attributes: { id: }.merge(attributes) }] }
  end

  def response(code, body = {})
    FakeAudit::Response.new(code, JSON.generate(body))
  end

  class FakeAudit < OPSd::DigitalOceanTeardownAudit
    Response = Struct.new(:code, :body)
    attr_reader :requests, :responses

    def initialize(**options)
      super(token: "fake-token", **options)
      @requests = []
      @responses = {}
    end

    private

    def request(path)
      @requests << path
      response = @responses.fetch(path, Response.new("404", "{}"))
      response.is_a?(Array) ? response.shift : response
    end

    def sleep(_seconds); end
  end
end
