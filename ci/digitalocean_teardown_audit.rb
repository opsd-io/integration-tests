# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "set"
require "timeout"
require "uri"

module OPSd
  # Capture IDs before teardown so the audit never needs to scan the account
  # or infer ownership from a name shared by concurrent runs.
  class DigitalOceanTeardownAudit
    STATE_TYPES = {
      "digitalocean_kubernetes_cluster" => "kubernetes/clusters",
      "digitalocean_droplet" => "droplets",
      "digitalocean_volume" => "volumes",
      "digitalocean_volume_snapshot" => "snapshots",
      "digitalocean_loadbalancer" => "load_balancers",
      "digitalocean_database_cluster" => "databases",
      "digitalocean_reserved_ip" => "reserved_ips",
      "digitalocean_vpc" => "vpcs",
      "digitalocean_firewall" => "firewalls",
      "digitalocean_project" => "projects"
    }.freeze
    ASSOCIATED_TYPES = { "load_balancers" => "load_balancers", "volumes" => "volumes", "volume_snapshots" => "snapshots" }.freeze
    TemporarilyUnavailable = Class.new(StandardError)

    def initialize(token:, timeout: 120)
      @token = token
      @timeout = timeout
      @paths = Set.new
      @inventory_errors = Set.new
    end

    def capture(state_path)
      if state_path.file?
        state = JSON.parse(state_path.read)
        state.fetch("resources", []).each do |resource|
          type = resource.fetch("type")
          next unless resource["mode"] == "managed" && STATE_TYPES.key?(type)

          resource.fetch("instances").each do |instance|
            attributes = instance.fetch("attributes")
            add(STATE_TYPES.fetch(type), attributes.fetch(type == "digitalocean_reserved_ip" ? "ip_address" : "id"))
          end
        end
      end

      @paths.grep(%r{\A/v2/kubernetes/clusters/[^/]+\z}).each { |cluster| capture_cluster(cluster) }
    rescue JSON::ParserError, KeyError, TypeError, SystemCallError => error
      @inventory_errors.add("Unable to read local provisioning state (#{error.class})")
    rescue RuntimeError, TemporarilyUnavailable => error
      @inventory_errors.add(error.message)
    end

    def verify!
      remaining = @paths.to_a
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
      until remaining.empty?
        remaining.reject! do |path|
          request(path).code == "404"
        rescue TemporarilyUnavailable
          false
        end
        break if remaining.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(10)
      end

      errors = @inventory_errors.to_a
      errors << "No managed DigitalOcean IDs were captured" if @paths.empty?
      errors << "DigitalOcean resources still present: #{remaining.join(', ')}" unless remaining.empty?
      raise errors.join("\n") unless errors.empty?

      puts "Verified removal of #{@paths.size} tracked DigitalOcean resources."
    end

    private

    def capture_cluster(path)
      cluster = document(path)
      return unless cluster

      cluster.fetch("kubernetes_cluster").fetch("node_pools").each do |pool|
        pool.fetch("nodes").each do |node|
          id = node["droplet_id"]
          add("droplets", id) unless id.to_s.strip.empty?
        end
      end
      associated = document("#{path}/destroy_with_associated_resources")
      return unless associated

      ASSOCIATED_TYPES.each do |key, collection|
        Array(associated[key]).each { |resource| add(collection, resource.fetch("id")) }
      end
    end

    def add(collection, id)
      raise "Missing or invalid ID for #{collection}" unless id.to_s.match?(/\A[a-zA-Z0-9][a-zA-Z0-9.-]*\z/)

      @paths.add("/v2/#{collection}/#{id}")
    end

    def document(path)
      attempts ||= 0
      attempts += 1
      response = request(path)
      JSON.parse(response.body) unless response.code == "404"
    rescue TemporarilyUnavailable
      raise if attempts >= 3

      sleep(2)
      retry
    rescue JSON::ParserError
      raise "DigitalOcean returned invalid JSON for #{path}"
    end

    def request(path)
      uri = URI("https://api.digitalocean.com#{path}")
      request = Net::HTTP::Get.new(uri)
      request["Authorization"] = "Bearer #{@token}"
      response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
        http.request(request)
      end
      return response if %w[200 404].include?(response.code)

      if response.code == "429" || response.is_a?(Net::HTTPServerError)
        raise TemporarilyUnavailable, "DigitalOcean returned HTTP #{response.code} for #{path}"
      end
      raise "DigitalOcean returned HTTP #{response.code} for #{path}"
    rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => error
      raise TemporarilyUnavailable, "DigitalOcean API unavailable for #{path} (#{error.class})"
    end
  end
end
