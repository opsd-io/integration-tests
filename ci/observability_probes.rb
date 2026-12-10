# frozen_string_literal: true

require "json"
require "securerandom"
require "time"

require_relative "monitoring_persistence"

module OPSd
  class ObservabilityProbes
    IMAGE = "docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"
    NAMESPACE = "monitoring"
    KUBELET_QUERY = { "query" => 'up{job="kubelet"}' }.freeze
    ALERTMANAGER = "statefulset/alertmanager-kube-prometheus-stack-alertmanager"

    def initialize(cluster:, kubectl:, grafana_token:, timeout:)
      @cluster = cluster
      @kubectl = kubectl
      @grafana_token = grafana_token
      @timeout = timeout
    end

    def run(alertmanager: nil)
      with_api(MonitoringPersistence::PROMETHEUS) do |api|
        wait_for("healthy kubelet targets in Prometheus") do
          targets = api.request("GET", "/api/v1/targets", query: { state: "active" }).fetch("data").fetch("activeTargets")
          kubelets = targets.select { |target| target.dig("labels", "job") == "kubelet" }
          !kubelets.empty? && kubelets.all? { |target| target["health"] == "up" }
        end
      end
      with_api(MonitoringPersistence::GRAFANA) do |api|
        verify_grafana_source(api, "prometheus")
        verify_grafana_source(api, "loki")
        wait_for("a kubelet sample through the Grafana Prometheus data source") do
          samples = api.request("GET", "/api/datasources/proxy/uid/prometheus/api/v1/query",
                                query: KUBELET_QUERY, token: @grafana_token).fetch("data").fetch("result")
          samples.any? { |sample| sample.fetch("value").last == "1" }
        end
      end
      verify_log_ingestion
      verify_alert_routes(alertmanager)
    end

    private

    def verify_grafana_source(api, type)
      source = api.request("GET", "/api/datasources/uid/#{type}", token: @grafana_token)
      raise "Grafana data source #{type} has the wrong type" unless source.fetch("type") == type
    end

    def verify_log_ingestion
      name = "opsd-observability-#{SecureRandom.hex(6)}"
      now = Time.now.utc.iso8601(6)
      start = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      metadata = { "name" => name, "namespace" => NAMESPACE }
      pod = {
        "apiVersion" => "v1", "kind" => "Pod", "metadata" => metadata,
        "spec" => {
          "restartPolicy" => "Never", "automountServiceAccountToken" => false, "activeDeadlineSeconds" => @timeout * 3,
          "containers" => [{
            "name" => "marker", "image" => IMAGE,
            "command" => ["sh", "-c", 'while true; do printf "%s\n" "$1"; sleep 3; done', "--", "pod-#{name}"],
            "securityContext" => {
              "runAsUser" => 65534, "runAsNonRoot" => true, "allowPrivilegeEscalation" => false,
              "readOnlyRootFilesystem" => true, "capabilities" => { "drop" => ["ALL"] },
              "seccompProfile" => { "type" => "RuntimeDefault" }
            }
          }]
        }
      }
      create(pod)
      @kubectl.call("-n", NAMESPACE, "wait", "pod/#{name}", "--for=condition=Ready", "--timeout=#{@timeout}s")
      live = JSON.parse(@kubectl.call("-n", NAMESPACE, "get", "pod", name, "-o", "json"))
      create({
        "apiVersion" => "events.k8s.io/v1", "kind" => "Event", "metadata" => metadata,
        "regarding" => metadata.merge("apiVersion" => "v1", "kind" => "Pod", "uid" => live.dig("metadata", "uid")),
        "eventTime" => now, "reportingController" => "opsd.io/observability-ci", "reportingInstance" => name,
        "action" => "ObservabilityProbe", "reason" => "OPSdTest", "note" => "event-#{name}", "type" => "Normal"
      })
      queries = {
        "pod-#{name}" => %({job="kubernetes-pods",namespace="#{NAMESPACE}",pod="#{name}"}),
        "event-#{name}" => %({job="kubernetes-events",namespace="#{NAMESPACE}"})
      }
      with_api(MonitoringPersistence::LOKI) do |api|
        verify_logs(api, queries, start, "/loki/api/v1/query_range")
      end
      with_api(MonitoringPersistence::GRAFANA) do |api|
        verify_logs(api, queries, start, "/api/datasources/proxy/uid/loki/loki/api/v1/query_range", token: @grafana_token)
      end
      puts "Verified the Alloy pod log and Kubernetes event in Loki and through Grafana."
    ensure
      failure = $!
      begin
        @kubectl.call("-n", NAMESPACE, "delete", "pod/#{name}", "event.events.k8s.io/#{name}",
                      "--ignore-not-found", "--timeout=60s")
      rescue StandardError => error
        raise unless failure

        warn "Observability probe cleanup failed: #{error.message}"
      end
    end

    def verify_logs(api, queries, start, path, token: nil)
      wait_for("both Alloy markers via #{path}") do
        queries.all? do |marker, selector|
          query = { "query" => %(#{selector} |= "#{marker}"), "start" => start, "limit" => 20 }
          streams = api.request("GET", path, query:, token:).fetch("data").fetch("result")
          streams.any? { |stream| stream.fetch("values").any? { |_, line| line.include?(marker) } }
        end
      end
    end

    def verify_alert_routes(config)
      return if config&.fetch("enabled", true) == false

      destinations = Array(config&.dig("config", "receivers")).filter_map do |receiver|
        counts = %w[email slack].to_h { |integration| [integration, Array(receiver["#{integration}_configs"]).size] }
        [receiver.fetch("name"), counts] if counts.values.any?(&:positive?)
      end.to_h
      return if destinations.empty?

      expected = %w[email slack].to_h do |integration|
        [integration, destinations.values.sum { |counts| counts.fetch(integration) }]
      end

      pod = @cluster.ready_pod(ALERTMANAGER, require_claims: false)
      @cluster.with_api(pod, 9093) do |api|
        before = notification_counters(api, destinations.keys)
        now = Time.now.utc
        name = "OPSdCI#{SecureRandom.hex(6)}"
        alert = {
          "labels" => { "alertname" => name, "notification_scope" => "opsd", "severity" => "warning" },
          "annotations" => { "summary" => "Synthetic OPSd CI alert" },
          "startsAt" => now.iso8601, "endsAt" => (now + @timeout * 2).iso8601
        }
        begin
          api.request("POST", "/api/v2/alerts", body: [alert])
          wait_for("the configured Alertmanager receiver routes") do
            groups = api.request("GET", "/api/v2/alerts/groups", query: { filter: %(alertname="#{name}"), muted: false })
            (destinations.keys - groups.map { |group| group.fetch("receiver").fetch("name") }).empty?
          end
          wait_for("successful Alertmanager notification requests") do
            after = notification_counters(api, destinations.keys)
            expected.all? do |integration, count|
              count.zero? || (
                after.fetch(integration).fetch(:sent) - before.fetch(integration).fetch(:sent) >= count &&
                after.fetch(integration).fetch(:failed) == before.fetch(integration).fetch(:failed)
              )
            end
          end
        ensure
          failure = $!
          begin
            api.request("POST", "/api/v2/alerts", body: [alert.merge("endsAt" => Time.now.utc.iso8601)])
          rescue StandardError => error
            raise unless failure

            warn "Unable to resolve the synthetic Alertmanager alert: #{error.message}"
          end
        end
      end
      puts "Verified receiver routing and successful notification requests in Alertmanager."
    end

    def notification_counters(api, receivers)
      counters = %w[email slack].to_h { |integration| [integration, { sent: 0, failed: 0 }] }
      api.request("GET", "/metrics", parse_json: false).each_line do |line|
        metric = line.match(/\Aalertmanager_notification_requests_(failed_)?total\{([^}]+)\}\s+(\S+)/)
        next unless metric

        labels = metric[2]
        integration = labels[/\bintegration="(email|slack)"/, 1]
        receiver = labels[/\breceiver_name="([^"]+)"/, 1]
        next unless integration && (!receiver || receivers.include?(receiver))

        counters.fetch(integration)[metric[1] ? :failed : :sent] += Float(metric[3])
      end
      counters
    end

    def create(resource)
      @kubectl.call("create", "-f", "-", input: JSON.generate(resource))
    end

    def with_api(target, &block)
      workload, port = target
      @cluster.with_api(@cluster.ready_pod(workload), port, &block)
    end

    def wait_for(description)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
      loop do
        return if yield
        raise "Timed out waiting for #{description}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(3)
      end
    end
  end
end
