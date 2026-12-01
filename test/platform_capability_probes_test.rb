# frozen_string_literal: true

require "minitest/autorun"
require "pathname"
require "stringio"
require "tmpdir"

require_relative "../ci/platform_capability_probes"

class PlatformCapabilityProbesTest < Minitest::Test
  def test_skips_capabilities_absent_from_render
    with_render do |rendered|
      probes = FastProbes.new(rendered:, kubectl: ->(*) { flunk "Unexpected Kubernetes call" },
                              monitoring_cluster: nil, bastion: nil)

      probes.run
      probes.clean_up
    end
  end

  def test_checks_gateway_service_and_removes_it_after_the_gateway
    with_render do |rendered|
      write(rendered, "10-infrastructure/gateways/private.yaml", {
        "kind" => "Gateway", "metadata" => { "namespace" => "default", "name" => "private" },
        "spec" => { "listeners" => [], "infrastructure" => { "annotations" => { FastProbes::NETWORK_ANNOTATION => "INTERNAL" } } }
      })
      gateway = { "metadata" => { "uid" => "gateway-uid", "generation" => 1 }, "status" => {
        "conditions" => %w[Accepted Programmed].map { |type| { "type" => type, "status" => "True", "observedGeneration" => 1 } },
        "addresses" => [{ "value" => "10.0.0.5" }]
      } }
      service = { "metadata" => { "name" => "gateway-service", "ownerReferences" => [{ "kind" => "Gateway", "uid" => "gateway-uid" }],
                                  "annotations" => { FastProbes::NETWORK_ANNOTATION => "INTERNAL" } },
                  "spec" => { "type" => "LoadBalancer" },
                  "status" => { "loadBalancer" => { "ingress" => [{ "ip" => "10.0.0.5" }] } } }
      deleted = []
      kubectl = lambda do |*args|
        case args.take(4)
        when ["-n", "default", "get", FastProbes::GATEWAY_TYPE] then JSON.generate(gateway)
        when ["-n", "default", "get", "services"] then JSON.generate("items" => [service])
        else deleted << args[3, 2]
        end
      end
      probes = FastProbes.new(rendered:, kubectl:, monitoring_cluster: nil, bastion: nil)

      capture_io { probes.run }
      probes.clean_up
      assert_equal [[FastProbes::GATEWAY_TYPE, "private"], ["service", "gateway-service"]], deleted

      service.fetch("metadata").delete("annotations")
      assert_raises(RuntimeError) { probes.run }
    end
  end

  def test_matches_the_csi_volume_to_the_actual_claim
    with_render do |rendered|
      write(rendered, "20-monitoring/loki.yaml", {
        "spec" => { "source" => { "helm" => { "valuesObject" => { "singleBinary" => { "persistence" => { "enabled" => true } } } } } }
      })
      cluster = Object.new
      def cluster.ready_pod(_workload)
        Struct.new(:claims).new({ "claim" => ["claim-uid", "pvc-volume"] })
      end
      pv = { "spec" => { "csi" => { "driver" => "dobs.csi.digitalocean.com" },
                         "claimRef" => { "namespace" => "monitoring", "name" => "claim", "uid" => "claim-uid" } },
             "status" => { "phase" => "Bound" } }
      kubectl = ->(*) { JSON.generate(pv) }
      probes = FastProbes.new(rendered:, kubectl:, monitoring_cluster: cluster, bastion: nil)

      capture_io { probes.run }
      pv.fetch("spec").fetch("claimRef")["uid"] = "different-claim"
      assert_raises(RuntimeError) { probes.run }
    end
  end

  def test_requires_external_secrets_to_materialize_the_marker
    with_render do |rendered|
      write(rendered, "10-infrastructure/external-secrets.yaml", { "kind" => "Application" })
      calls = []
      marker = Base64.strict_encode64("opsd-external-secrets-probe")
      kubectl = lambda do |*args|
        calls << args
        if args.include?("externalsecrets.external-secrets.io")
          JSON.generate("status" => { "conditions" => [{ "type" => "Ready", "status" => "True" }] })
        elsif args.include?("opsd-probe-output")
          marker
        end
      end
      probes = FastProbes.new(rendered:, kubectl:, monitoring_cluster: nil, bastion: nil)

      capture_io { probes.run }
      probes.clean_up
      assert calls.any? { |args| args.take(3) == ["delete", "namespace", FastProbes::PROBE_NAMESPACE] }
      marker = "wrong-value"
      assert_raises(RuntimeError) { probes.run }
    end
  end

  def test_tls_checks_the_served_certificate_and_hostname
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=gateway.example.test")
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 60
    cert.sign(key, OpenSSL::Digest.new("SHA256"))

    TCPServer.open("127.0.0.1", 0) do |socket|
      context = OpenSSL::SSL::SSLContext.new
      context.cert = cert
      context.key = key
      server = OpenSSL::SSL::SSLServer.new(socket, context)
      worker = Thread.new do
        2.times { server.accept.close }
      end
      probes = FastProbes.new(rendered: nil, kubectl: nil, monitoring_cluster: nil, bastion: nil)

      assert probes.send(:verified_certificate?, "127.0.0.1", socket.addr[1], "gateway.example.test", cert)
      refute probes.send(:verified_certificate?, "127.0.0.1", socket.addr[1], "other.example.test", cert)
      worker.value
    ensure
      worker&.kill
    end
  end

  def test_attaches_the_tls_probe_to_the_expected_listener
    with_render do |rendered|
      route = nil
      kubectl = lambda do |*args, input: nil|
        route = JSON.parse(input) if input
        if args.include?("httproutes.gateway.networking.k8s.io")
          JSON.generate("metadata" => { "generation" => 1 }, "status" => { "parents" => [{
            "parentRef" => { "name" => "private" },
            "conditions" => [{ "type" => "Accepted", "status" => "True", "observedGeneration" => 1 }]
          }] })
        end
      end
      probes = FastProbes.new(rendered:, kubectl:, monitoring_cluster: nil, bastion: nil)

      probes.send(:attach_https_route, "default", "private", { "hostname" => "gateway.example.test", "name" => "https" })
      assert_equal [{ "namespace" => "default", "name" => "private", "sectionName" => "https" }], route.dig("spec", "parentRefs")
      assert_equal ["gateway.example.test"], route.dig("spec", "hostnames")
    end
  end

  private

  def with_render
    Dir.mktmpdir { |directory| yield Pathname(directory) }
  end

  def write(rendered, path, document)
    target = rendered.join("layers", path)
    target.dirname.mkpath
    target.write(YAML.dump(document))
  end

  class FastProbes < OPSd::PlatformCapabilityProbes
    private

    def wait_for(description, **)
      yield || raise(description)
    end
  end
end
