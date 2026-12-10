# frozen_string_literal: true

require "json"
require "net/http"
require "yaml"

module OPSd
  class DigitalOceanReleaseSmoke
    def initialize(token:, http_client: Net::HTTP)
      @token = token
      @http_client = http_client
    end

    def update_manifest!(manifest_path)
      manifest = YAML.load_file(manifest_path)
      config = manifest.fetch("spec").fetch("compute_groups").first.fetch("config")
      raise "Release smoke test must start with automatic upgrades disabled" unless config["auto_upgrade"] == false

      config["auto_upgrade"] = true
      manifest_path.write(YAML.dump(manifest))
    end

    def verify_plan!(plan)
      changes = plan.fetch("resource_changes")
      cluster = changes.find { |resource| resource.fetch("type") == "digitalocean_kubernetes_cluster" }
      change = cluster&.fetch("change")
      replaces_resource = changes.any? { |resource| resource.dig("change", "actions").include?("delete") }
      return if !replaces_resource && change && change.fetch("actions") == ["update"] &&
        change.dig("before", "auto_upgrade") == false && change.dig("after", "auto_upgrade") == true

      raise "Release smoke test must update automatic upgrades in place without destroying resources"
    end

    def verify_cluster!(state_path, auto_upgrade:)
      state = JSON.parse(state_path.read)
      id = state.fetch("outputs").fetch("cluster_id").fetch("value")
      raise "Release smoke test did not preserve the cluster ID" if @cluster_id && id != @cluster_id
      raise "Invalid cluster ID in release smoke test state" unless id.match?(/\A[0-9a-f-]{36}\z/i)

      @cluster_id = id
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 120
      loop do
        cluster = read_cluster(id)
        return if cluster["id"] == id && cluster.dig("status", "state") == "running" &&
          cluster["auto_upgrade"] == auto_upgrade

        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(5)
      end
      raise "DOKS did not report readiness with the expected automatic upgrade setting"
    end

    private

    def read_cluster(id)
      request = Net::HTTP::Get.new("/v2/kubernetes/clusters/#{id}")
      request["Authorization"] = "Bearer #{@token}"
      response = @http_client.start("api.digitalocean.com", 443, use_ssl: true, open_timeout: 10, read_timeout: 15) do |http|
        http.request(request)
      end
      return JSON.parse(response.body).fetch("kubernetes_cluster") if response.is_a?(Net::HTTPSuccess)
      return {} if response.code.to_i == 429 || response.code.to_i >= 500

      raise "Could not read the DOKS cluster during release qualification (HTTP #{response.code})"
    end
  end
end
