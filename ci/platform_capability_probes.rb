# frozen_string_literal: true

require "base64"
require "ipaddr"
require "json"
require "openssl"
require "resolv"
require "socket"
require "timeout"
require "yaml"

require_relative "monitoring_persistence"

module OPSd
  class PlatformCapabilityProbes
    PROBE_NAMESPACE = "opsd-ci-platform-check"
    GATEWAY_TYPE = "gateways.gateway.networking.k8s.io"
    NETWORK_ANNOTATION = "service.beta.kubernetes.io/do-loadbalancer-network"
    TIMEOUT = 300

    def initialize(rendered:, kubectl:, monitoring_cluster:, bastion:)
      @rendered = rendered
      @kubectl = kubectl
      @monitoring_cluster = monitoring_cluster
      @bastion = bastion
    end

    def run
      verify_storage
      gateways.each { |gateway| verify_gateway(gateway) }
      verify_external_secrets if @rendered.join("layers/10-infrastructure/external-secrets.yaml").file?
    end

    def clean_up
      @kubectl.call("delete", "namespace", PROBE_NAMESPACE, "--ignore-not-found", "--timeout=180s") if @probe_namespace
      gateways.each do |gateway|
        namespace, name = gateway.fetch("metadata").values_at("namespace", "name")
        live = get(namespace, GATEWAY_TYPE, name)
        next unless live

        services = gateway_services(namespace, live)
        @kubectl.call("-n", namespace, "delete", GATEWAY_TYPE, name, "--ignore-not-found",
                      "--cascade=foreground", "--timeout=180s")
        services.each do |service|
          @kubectl.call("-n", namespace, "delete", "service", service.dig("metadata", "name"),
                        "--ignore-not-found", "--timeout=180s")
        end
      end
    end

    private

    def gateways
      @gateways ||= @rendered.glob("layers/10-infrastructure/gateways/*.yaml").filter_map do |path|
        resource = YAML.safe_load_file(path)
        resource if resource.is_a?(Hash) && resource["kind"] == "Gateway"
      end
    end

    def monitoring_values(component)
      path = @rendered.join("layers", "20-monitoring", "#{component}.yaml")
      path.file? ? YAML.safe_load_file(path).dig("spec", "source", "helm", "valuesObject") || {} : {}
    end

    def verify_storage
      stack = monitoring_values("kube-prometheus-stack")
      loki = monitoring_values("loki")
      workloads = []
      workloads << MonitoringPersistence::GRAFANA.first if stack.dig("grafana", "persistence", "enabled") == true
      if stack.dig("prometheus", "prometheusSpec", "storageSpec", "volumeClaimTemplate")
        workloads << MonitoringPersistence::PROMETHEUS.first
      end
      workloads << MonitoringPersistence::LOKI.first if loki.dig("singleBinary", "persistence", "enabled") == true
      workloads.each do |workload|
        wait_for("DOKS volumes for #{workload}", retry_errors: true) do
          claims = @monitoring_cluster.ready_pod(workload).claims
          claims.all? do |name, (uid, volume)|
            pv = get(nil, "pv", volume)
            pv && pv.dig("status", "phase") == "Bound" &&
              pv.dig("spec", "csi", "driver") == "dobs.csi.digitalocean.com" &&
              pv.dig("spec", "claimRef").to_h.values_at("namespace", "name", "uid") == ["monitoring", name, uid]
          end
        end
        puts "Verified DOKS block storage for #{workload}"
      end
    end

    def verify_gateway(desired)
      namespace, name = desired.fetch("metadata").values_at("namespace", "name")
      private_gateway = desired.dig("spec", "infrastructure", "annotations", NETWORK_ANNOTATION) == "INTERNAL"
      address = wait_for("Gateway #{namespace}/#{name} and its LoadBalancer") do
        gateway = get(namespace, GATEWAY_TYPE, name)
        next unless gateway && condition?(gateway, "Accepted") && condition?(gateway, "Programmed")

        addresses = Array(gateway.dig("status", "addresses")).filter_map { |item| item["value"] }
        gateway_services(namespace, gateway).filter_map do |service|
          next unless service.dig("spec", "type") == "LoadBalancer"

          is_internal = service.dig("metadata", "annotations", NETWORK_ANNOTATION) == "INTERNAL"
          next unless is_internal == private_gateway

          ingress = Array(service.dig("status", "loadBalancer", "ingress")).filter_map { |item| item["ip"] || item["hostname"] }
          (addresses & ingress).first
        end.first
      end
      puts "Verified Gateway #{namespace}/#{name} and its LoadBalancer at #{address}"

      desired.dig("spec", "listeners").each do |listener|
        if listener["protocol"] == "HTTPS" && !listener["hostname"].to_s.empty?
          verify_dns_tls(namespace, name, listener, address, private_gateway:)
        end
      end
    end

    def gateway_services(namespace, gateway)
      uid = gateway.fetch("metadata").fetch("uid")
      get(namespace, "services").fetch("items").select do |service|
        Array(service.dig("metadata", "ownerReferences")).any? { |owner| owner.values_at("kind", "uid") == ["Gateway", uid] }
      end
    end

    def verify_dns_tls(namespace, name, listener, address, private_gateway:)
      hostname = listener.fetch("hostname")
      port = listener.fetch("port")
      attach_https_route(namespace, name, listener)
      wait_for("DNS #{hostname} pointing to the Gateway") do
        target = dns_addresses(address)
        resolved = dns_addresses(hostname)
        !resolved.empty? && (resolved - target).empty?
      end

      secret = listener.dig("tls", "certificateRefs").first.fetch("name")
      expected = wait_for("TLS certificate for Gateway #{namespace}/#{name}") do
        value = @kubectl.call("-n", namespace, "get", "secret", secret,
                              "--ignore-not-found", "-o", 'jsonpath={.data.tls\.crt}', "--request-timeout=10s")
        OpenSSL::X509::Certificate.new(Base64.strict_decode64(value)) unless value.empty?
      end
      if private_gateway
        raise "A bastion connection is required to probe a private HTTPS Gateway" unless @bastion

        port = @bastion.forward_port(address, port)
        address = "127.0.0.1"
      end
      wait_for("Gateway #{namespace}/#{name} serving the expected certificate", retry_errors: true) do
        verified_certificate?(address, port, hostname, expected)
      end
      puts "Verified Gateway DNS and TLS for #{hostname}"
    end

    def attach_https_route(namespace, name, listener)
      ensure_probe_namespace
      # Attach a redirect-only route so the listener has no test backend to provision.
      route = {
        "apiVersion" => "gateway.networking.k8s.io/v1",
        "kind" => "HTTPRoute",
        "metadata" => { "name" => name, "namespace" => PROBE_NAMESPACE },
        "spec" => {
          "hostnames" => [listener.fetch("hostname")],
          "parentRefs" => [{ "name" => name, "namespace" => namespace, "sectionName" => listener.fetch("name") }],
          "rules" => [{
            "matches" => [{ "path" => { "type" => "Exact", "value" => "/__opsd_ci_tls" } }],
            "filters" => [{
              "type" => "RequestRedirect", "requestRedirect" => { "path" => { "type" => "ReplaceFullPath", "replaceFullPath" => "/" } }
            }]
          }]
        }
      }
      @kubectl.call("create", "-f", "-", input: JSON.generate(route))
      wait_for("HTTPS route on Gateway #{namespace}/#{name}") do
        live = get(PROBE_NAMESPACE, "httproutes.gateway.networking.k8s.io", name)
        Array(live&.dig("status", "parents")).any? do |parent|
          parent.dig("parentRef", "name") == name && parent.fetch("conditions").any? do |condition|
            condition.values_at("type", "status", "observedGeneration") == ["Accepted", "True", live.dig("metadata", "generation")]
          end
        end
      end
    end

    def dns_addresses(host)
      [IPAddr.new(host).to_s]
    rescue IPAddr::InvalidAddressError
      Resolv::DNS.open do |dns|
        dns.timeouts = 3
        dns.getaddresses(host).map { |address| IPAddr.new(address.to_s).to_s }
      end
    end

    def verified_certificate?(address, port, hostname, expected)
      Timeout.timeout(10) do
        Socket.tcp(address, port, connect_timeout: 5) do |socket|
          # Match the leaf provisioned by cert-manager. This also supports ACME staging.
          ssl = OpenSSL::SSL::SSLSocket.new(socket)
          ssl.hostname = hostname
          ssl.connect
          cert = ssl.peer_cert
          now = Time.now
          cert.to_der == expected.to_der && cert.not_before <= now && now < cert.not_after &&
            OpenSSL::SSL.verify_certificate_identity(cert, hostname)
        end
      end
    end

    def verify_external_secrets
      ensure_probe_namespace
      @kubectl.call("-n", PROBE_NAMESPACE, "create", "-f", File.expand_path("external_secrets_probe.yaml", __dir__))
      wait_for("External Secrets reconciliation") do
        external = get(PROBE_NAMESPACE, "externalsecrets.external-secrets.io", "opsd-probe")
        next unless external && condition?(external, "Ready")

        value = @kubectl.call("-n", PROBE_NAMESPACE, "get", "secret", "opsd-probe-output",
                              "--ignore-not-found", "-o", "jsonpath={.data.marker}", "--request-timeout=10s")
        value == Base64.strict_encode64("opsd-external-secrets-probe")
      end
      puts "Verified External Secrets created the target Secret from its Kubernetes SecretStore"
    end

    def ensure_probe_namespace
      return if @probe_namespace

      @kubectl.call("create", "namespace", PROBE_NAMESPACE)
      @probe_namespace = true
    end

    def condition?(resource, type)
      generation = resource.dig("metadata", "generation")
      Array(resource.dig("status", "conditions")).any? do |condition|
        condition.values_at("type", "status") == [type, "True"] &&
          (!condition.key?("observedGeneration") || condition["observedGeneration"] == generation)
      end
    end

    def get(namespace, *args)
      scope = namespace ? ["-n", namespace] : []
      output = @kubectl.call(*scope, "get", *args, "--ignore-not-found", "-o", "json", "--request-timeout=10s")
      JSON.parse(output) unless output.empty?
    end

    def wait_for(description, retry_errors: false)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TIMEOUT
      last_error = nil
      loop do
        begin
          result = yield
          return result if result
        rescue RuntimeError, IOError, SocketError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => error
          raise unless retry_errors

          last_error = error
        end
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise "Timed out waiting for #{description}#{": #{last_error.message}" if last_error}"
        end
        sleep(5)
      end
    end
  end
end
