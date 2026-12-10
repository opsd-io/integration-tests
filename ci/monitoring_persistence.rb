# frozen_string_literal: true

require "json"
require "net/http"
require "open3"
require "openssl"
require "securerandom"
require "timeout"
require "uri"

module OPSd
  class MonitoringCluster
    Pod = Struct.new(:name, :uid, :claims, keyword_init: true)

    def initialize(context:, namespace:, timeout:, environment: {})
      @kubectl = ["kubectl", "--context", context, "--namespace", namespace]
      @timeout = timeout
      @environment = environment
    end

    def ready_pod(workload, require_claims: true)
      controller = JSON.parse(kubectl("get", workload, "-o", "json"))
      selector = controller.dig("spec", "selector", "matchLabels")
      raise "#{workload} has no pod selector" if !selector || selector.empty?

      labels = selector.map { |key, value| "#{key}=#{value}" }.join(",")
      pods = JSON.parse(kubectl("get", "pods", "-l", labels, "-o", "json")).fetch("items")
      active = pods.reject { |pod| pod.dig("metadata", "deletionTimestamp") }
      raise "#{workload} must have exactly one active pod" unless active.size == 1

      pod = active.first
      ready = Array(pod.dig("status", "conditions")).any? { |condition| condition.values_at("type", "status") == %w[Ready True] }
      raise "#{workload} pod is not Ready" unless ready

      claims = Array(pod.dig("spec", "volumes")).filter_map { |volume| volume.dig("persistentVolumeClaim", "claimName") }
      raise "#{workload} pod has no persistent volume claim" if require_claims && claims.empty?

      volumes = claims.to_h do |name|
        claim = JSON.parse(kubectl("get", "pvc", name, "-o", "json"))
        volume = claim.dig("spec", "volumeName")
        raise "PVC #{name} is not bound" unless claim.dig("status", "phase") == "Bound" && volume && !volume.empty?

        [name, [claim.fetch("metadata").fetch("uid"), volume]]
      end
      Pod.new(name: pod.fetch("metadata").fetch("name"), uid: pod.fetch("metadata").fetch("uid"), claims: volumes)
    end

    def restart(workload)
      kubectl("rollout", "restart", workload)
      kubectl("rollout", "status", workload, "--timeout=#{@timeout}s", request_timeout: @timeout + 10)
      ready_pod(workload)
    end

    def with_api(pod, remote_port)
      args = ["port-forward", "--address", "127.0.0.1", "--pod-running-timeout=#{@timeout}s", "pod/#{pod.name}", ":#{remote_port}"]
      Open3.popen2e(@environment, *@kubectl, *args) do |stdin, output, worker|
        stdin.close
        begin
          local_port = forwarding_port(output, pod.name, remote_port)
          raise "Port-forward to #{pod.name}:#{remote_port} failed" unless local_port

          yield MonitoringAPI.new(local_port.to_i)
        ensure
          stop_forwarding(worker)
        end
      end
    end

    private

    def forwarding_port(output, pod_name, remote_port)
      Timeout.timeout(@timeout) do
        output.each_line.lazy.filter_map { |line| line[/\AForwarding from 127\.0\.0\.1:(\d+) -> /, 1] }.first
      end
    rescue Timeout::Error
      raise "Port-forward to #{pod_name}:#{remote_port} exceeded #{@timeout}s"
    end

    def stop_forwarding(worker)
      return unless worker.alive?

      Process.kill("TERM", worker.pid)
      Process.kill("KILL", worker.pid) unless worker.join(3)
    rescue Errno::ESRCH
      # The port-forward may already have exited when the pod disappears.
    end

    def kubectl(*args, request_timeout: 30)
      stdout, stderr, status = Open3.capture3(@environment, *@kubectl, "--request-timeout=#{request_timeout}s", *args)
      raise "kubectl #{args.join(' ')} failed: #{stderr.strip}" unless status.success?

      stdout
    end
  end

  class MonitoringAPI
    def initialize(port, hostname: "127.0.0.1", tls: false)
      @http = Net::HTTP.new(hostname, port, nil)
      @http.use_ssl = tls
      @http.verify_mode = OpenSSL::SSL::VERIFY_PEER if tls
      @http.open_timeout = 5
      @http.read_timeout = 15
    end

    def request(method, path, query: nil, body: nil, token: nil, basic_auth: nil, allow_missing: false, parse_json: true)
      path = "#{path}?#{URI.encode_www_form(query)}" if query
      headers = { "Accept" => parse_json ? "application/json" : "text/plain" }
      headers["Content-Type"] = "application/json" if body
      headers["Authorization"] = "Bearer #{token}" if token
      request = Net::HTTPGenericRequest.new(method, !body.nil?, true, path, headers)
      request.basic_auth(*basic_auth) if basic_auth
      request.body = JSON.generate(body) if body
      response = @http.request(request)
      return if allow_missing && response.code == "404"
      raise "#{method} #{path.split('?').first} returned HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
      return response.body unless parse_json

      JSON.parse(response.body) unless response.body.nil? || response.body.empty?
    end
  end

  class MonitoringPersistence
    PROMETHEUS = ["statefulset/prometheus-kube-prometheus-stack-prometheus", 9090].freeze
    GRAFANA = ["deployment/kube-prometheus-stack-grafana", 3000].freeze
    LOKI = ["statefulset/loki", 3100].freeze
    GRAFANA_DASHBOARDS = "/apis/dashboard.grafana.app/v1/namespaces/default/dashboards"
    LOKI_JOB = "opsd-persistence-test"

    def initialize(cluster:, grafana_token:, timeout:, output: $stdout, error: $stderr)
      @cluster = cluster
      @grafana_token = grafana_token
      @timeout = timeout
      @output = output
      @error = error
    end

    def run
      # Preflight every target before the first restart.
      before = [GRAFANA, PROMETHEUS, LOKI].to_h { |target| [target, @cluster.ready_pod(target.first)] }
      verify_grafana(before.fetch(GRAFANA))
      verify_prometheus(before.fetch(PROMETHEUS))
      verify_loki(before.fetch(LOKI))
    end

    private

    def verify_grafana(before)
      name = "opsd-persistence-#{SecureRandom.hex(10)}"
      path = "#{GRAFANA_DASHBOARDS}/#{name}"
      spec = { "title" => name, "schemaVersion" => 39, "panels" => [] }
      dashboard = {
        "kind" => "Dashboard",
        "apiVersion" => "dashboard.grafana.app/v1",
        "metadata" => { "name" => name },
        "spec" => spec
      }

      begin
        identity = @cluster.with_api(before, GRAFANA.last) do |api|
          api.request("POST", GRAFANA_DASHBOARDS, body: dashboard, token: @grafana_token)
          grafana_dashboard_identity(api, path, name)
        end
        after = restart_and_check_claims(GRAFANA, before)
        @cluster.with_api(after, GRAFANA.last) do |api|
          raise "Grafana lost the persisted dashboard after restart" unless grafana_dashboard_identity(api, path, name) == identity
        end
        @output.puts "Grafana retained its dashboard on the same volume after restart."
      ensure
        active_error = $!
        begin
          pod = @cluster.ready_pod(GRAFANA.first)
          @cluster.with_api(pod, GRAFANA.last) do |api|
            api.request("DELETE", path, token: @grafana_token, allow_missing: true)
          end
        rescue StandardError => cleanup_error
          raise "Could not delete test dashboard #{name}: #{cleanup_error.message}" unless active_error

          @error.puts "Could not delete test dashboard #{name}: #{cleanup_error.message}"
        end
      end
    end

    def grafana_dashboard_identity(api, path, name)
      result = api.request("GET", path, token: @grafana_token)
      raise "Grafana test dashboard title did not match" unless result.dig("spec", "title") == name

      result.fetch("metadata").fetch("uid")
    end

    def verify_prometheus(before)
      # A fixed evaluation time and the underlying sample timestamp rule out
      # newly scraped data as evidence of pre-restart persistence.
      query, sample = @cluster.with_api(before, PROMETHEUS.last) do |api|
        wait_for("Prometheus has no successful scrape to check for persistence") do
          query = { "query" => "timestamp(up == 1)", "time" => Time.now.to_f }
          sample = prometheus_samples(api, query).first
          [query, sample] if sample
        end
      end

      after = restart_and_check_claims(PROMETHEUS, before)
      @cluster.with_api(after, PROMETHEUS.last) do |api|
        raise "Prometheus lost the historical scrape sample after restart" unless prometheus_samples(api, query).include?(sample)
      end
      @output.puts "Prometheus retained a historical scrape sample on the same volume after restart."
    end

    def prometheus_samples(api, query)
      response = api.request("GET", "/api/v1/query", query:)
      response.fetch("data").fetch("result").map { |sample| [sample.fetch("metric"), sample.fetch("value").last] }
    end

    def verify_loki(before)
      marker = "opsd-persistence-#{SecureRandom.hex(10)}"
      timestamp = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      query = { "query" => "{job=\"#{LOKI_JOB}\"} |= \"#{marker}\"", "start" => timestamp - 1_000_000_000, "end" => timestamp + 1 }
      stream = { "stream" => { "job" => LOKI_JOB }, "values" => [[timestamp.to_s, marker]] }
      @cluster.with_api(before, LOKI.last) do |api|
        api.request("POST", "/loki/api/v1/push", body: { "streams" => [stream] })
        wait_for_loki_log(api, query, timestamp, marker)
      end
      after = restart_and_check_claims(LOKI, before)
      @cluster.with_api(after, LOKI.last) { |api| wait_for_loki_log(api, query, timestamp, marker) }
      @output.puts "Loki retained its test log on the same volume after restart."
    end

    def wait_for_loki_log(api, query, timestamp, marker)
      wait_for("Loki test log was not queryable") do
        result = api.request("GET", "/loki/api/v1/query_range", query:).fetch("data").fetch("result")
        result.any? { |stream| stream.fetch("values").include?([timestamp.to_s, marker]) }
      end
    end

    def wait_for(failure)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
      loop do
        result = yield
        return result if result
        raise "#{failure} within #{@timeout}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(2)
      end
    end

    def restart_and_check_claims(target, before)
      workload = target.first
      after = @cluster.restart(workload)
      raise "#{workload} still has the original pod UID" if before.uid == after.uid
      raise "#{workload} did not reuse the original bound volumes" unless before.claims == after.claims

      after
    end
  end
end
