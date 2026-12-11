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

  def test_api_visibility_does_not_override_a_refresh_removal
    http = FakeHTTP.new(USER_API => [200])
    visibility = OPSd::DigitalOceanDatabaseVisibility.new(token: "fake", http_client: http)
    plan = { "resource_drift" => [resource(USER, "digitalocean_database_user", "delete")],
             "resource_changes" => [resource(USER, "digitalocean_database_user", "create")] }

    with_state do |state|
      _, diagnostics = capture_io do
        visibility.report_refresh_disagreements(OPSd::LifecyclePlan.missing_managed_addresses(plan), state)
      end
      assert_includes diagnostics, "Direct DigitalOcean read: HTTP 200 (resource exists)"
      refute_includes diagnostics, CLUSTER
      refute_includes diagnostics, "app/user"
      assert_raises(RuntimeError) { OPSd::LifecyclePlan.verify!(plan, removed_modules: []) }
    end
  end
end
