# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "tmpdir"

require_relative "../ci/monitoring_persistence"

class MonitoringPersistenceTest < Minitest::Test
  def test_checks_historical_data_and_can_be_repeated
    cluster = FakeCluster.new
    test = persistence_test(cluster)

    2.times { test.run }

    assert_equal expected_order * 2, cluster.restarts
    assert_equal 2, cluster.logs.size
    assert_empty cluster.dashboards
    cluster.scrape_queries.each_slice(2) { |before, after| assert_equal before, after }
  end

  def test_rejects_a_replacement_volume
    cluster = FakeCluster.new(replaced_volume: true)

    error = assert_raises(RuntimeError) { persistence_test(cluster).run }

    assert_includes error.message, "did not reuse the original bound volumes"
    assert_empty cluster.dashboards
  end

  def test_rejects_a_rollout_that_keeps_the_same_pod
    cluster = FakeCluster.new(unchanged_pod: true)

    error = assert_raises(RuntimeError) { persistence_test(cluster).run }

    assert_includes error.message, "still has the original pod UID"
    assert_empty cluster.dashboards
  end

  def test_rejects_a_new_sample_instead_of_the_historical_sample
    cluster = FakeCluster.new(lost: :prometheus)

    error = assert_raises(RuntimeError) { persistence_test(cluster).run }

    assert_includes error.message, "lost the historical scrape sample"
  end

  def test_rejects_a_missing_log_after_loki_restarts
    cluster = FakeCluster.new(lost: :loki)

    error = assert_raises(RuntimeError) { persistence_test(cluster).run }

    assert_includes error.message, "Loki test log was not queryable"
  end

  def test_port_forward_yields_before_the_kubectl_process_exits
    Dir.mktmpdir("opsd-kubectl-fixture") do |dir|
      executable = File.join(dir, "kubectl")
      File.write(executable, <<~RUBY)
        #!/usr/bin/env ruby
        $stdout.sync = true
        puts "Forwarding from 127.0.0.1:12345 -> 9090"
        sleep
      RUBY
      File.chmod(0o755, executable)
      original_path = ENV.fetch("PATH")
      begin
        ENV["PATH"] = "#{dir}#{File::PATH_SEPARATOR}#{original_path}"
        cluster = OPSd::MonitoringCluster.new(context: "fixture", namespace: "monitoring", timeout: 3)
        pod = OPSd::MonitoringCluster::Pod.new(name: "fixture-pod")

        assert_equal :connected, cluster.with_api(pod, 9090) { :connected }
      ensure
        ENV["PATH"] = original_path
      end
    end
  end

  private

  def persistence_test(cluster)
    OPSd::MonitoringPersistence.new(cluster:, grafana_token: "fixture-token", timeout: 0, output: StringIO.new)
  end

  def expected_order
    [OPSd::MonitoringPersistence::GRAFANA, OPSd::MonitoringPersistence::PROMETHEUS, OPSd::MonitoringPersistence::LOKI].map(&:first)
  end

  class FakeCluster
    attr_reader :restarts, :dashboards, :logs, :scrape_queries

    def initialize(replaced_volume: false, unchanged_pod: false, lost: nil)
      @replaced_volume = replaced_volume
      @unchanged_pod = unchanged_pod
      @lost = lost
      @restarts = []
      @dashboards = {}
      @logs = []
      @scrape_queries = []
      @sample = "1760000000"
    end

    def ready_pod(workload)
      generation = @restarts.count(workload)
      volume = @replaced_volume && generation.positive? ? "different-volume" : "volume"
      OPSd::MonitoringCluster::Pod.new(name: workload, uid: @unchanged_pod ? 1 : generation, claims: { "data" => ["claim", volume] })
    end

    def restart(workload)
      @restarts << workload
      @sample = "1760000001" if @lost == :prometheus && workload == OPSd::MonitoringPersistence::PROMETHEUS.first
      @logs.clear if @lost == :loki && workload == OPSd::MonitoringPersistence::LOKI.first
      ready_pod(workload)
    end

    def with_api(_pod, _port)
      yield self
    end

    def request(method, path, query: nil, body: nil, **)
      case path
      when "/api/v1/query"
        @scrape_queries << query
        { "data" => { "result" => [{ "metric" => { "job" => "kubelet" }, "value" => [query.fetch("time"), @sample] }] } }
      when "/loki/api/v1/push"
        @logs.concat(body.fetch("streams").first.fetch("values"))
      when "/loki/api/v1/query_range"
        { "data" => { "result" => [{ "values" => @logs }] } }
      else
        name = path.split("/").last
        case method
        when "POST"
          name = body.fetch("metadata").fetch("name")
          @dashboards[name] = body.merge("metadata" => { "uid" => name })
        when "GET"
          @dashboards.fetch(name)
        when "DELETE"
          @dashboards.delete(name)
        end
      end
    end
  end
end
