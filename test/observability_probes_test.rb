# frozen_string_literal: true

require "minitest/autorun"
require "stringio"

require_relative "../ci/observability_probes"

class ObservabilityProbesTest < Minitest::Test
  def test_follows_kubernetes_markers_through_loki_and_grafana
    cluster = FakeCluster.new
    calls = []
    kubectl = lambda do |*args, input: nil|
      calls << (input ? JSON.parse(input) : args)
      '{"metadata":{"uid":"pod-uid"}}' if args.include?("get")
    end
    probes = OPSd::ObservabilityProbes.new(cluster:, kubectl:, grafana_token: "test-token", timeout: 0)

    capture_io { probes.run }

    pod, event = calls.grep(Hash)
    assert_equal "Pod", pod.fetch("kind")
    assert_equal "Event", event.fetch("kind")
    assert_equal "pod-uid", event.dig("regarding", "uid")
    assert_equal 2, cluster.paths.count { |path| path == "/loki/api/v1/query_range" }
    assert_equal 2, cluster.paths.count { |path| path == "/api/datasources/proxy/uid/loki/loki/api/v1/query_range" }
    assert calls.last.include?("delete")
    refute_includes cluster.paths, "/api/v2/alerts"
  end

  def test_requires_notification_requests_to_succeed_for_every_configured_type
    cluster = FakeCluster.new
    probes = OPSd::ObservabilityProbes.new(cluster:, kubectl: nil, grafana_token: nil, timeout: 0)
    config = { "config" => { "receivers" => [{ "name" => "opsd-test", "email_configs" => [{}], "slack_configs" => [{}] }] } }

    capture_io { probes.send(:verify_alert_routes, config) }
    assert_equal 2, cluster.paths.count { |path| path == "/api/v2/alerts" }

    cluster = FakeCluster.new(fail_slack: true)
    probes = OPSd::ObservabilityProbes.new(cluster:, kubectl: nil, grafana_token: nil, timeout: 0)
    error = assert_raises(RuntimeError) { probes.send(:verify_alert_routes, config) }
    assert_match(/successful Alertmanager notification requests/, error.message)
    assert_equal 2, cluster.paths.count { |path| path == "/api/v2/alerts" }
  end

  class FakeCluster
    attr_reader :paths

    def initialize(fail_slack: false)
      @paths = []
      @fail_slack = fail_slack
    end

    def ready_pod(workload, **)
      workload
    end

    def with_api(_workload, _port)
      yield self
    end

    def request(_method, path, query: nil, **)
      @paths << path
      case path
      when "/api/v1/targets"
        { "data" => { "activeTargets" => [{ "labels" => { "job" => "kubelet" }, "health" => "up" }] } }
      when "/api/datasources/uid/prometheus", "/api/datasources/uid/loki"
        { "type" => path.split("/").last }
      when "/api/datasources/proxy/uid/prometheus/api/v1/query"
        { "data" => { "result" => [{ "value" => [1, "1"] }] } }
      when %r{/loki/api/v1/query_range\z}
        marker = query.fetch("query")[/\|= "([^"]+)"/, 1]
        { "data" => { "result" => [{ "values" => [["1", marker]] }] } }
      when "/api/v2/alerts/groups"
        [{ "receiver" => { "name" => "opsd-test" } }]
      when "/metrics"
        value = @paths.include?("/api/v2/alerts") ? 1 : 0
        <<~METRICS
          alertmanager_notification_requests_total{integration="email",receiver_name="opsd-test"} #{value}
          alertmanager_notification_requests_total{integration="slack",receiver_name="opsd-test"} #{value}
          alertmanager_notification_requests_failed_total{integration="slack",receiver_name="opsd-test"} #{@fail_slack ? value : 0}
        METRICS
      end
    end
  end
end
