# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module OPSd
  class DigitalOceanDatabaseVisibility
    COLLECTIONS = {
      "digitalocean_database_db" => "dbs",
      "digitalocean_database_user" => "users"
    }.freeze

    def initialize(token:, http_client: Net::HTTP, timeout: 45, poll_interval: 2)
      @token = token
      @http_client = http_client
      @timeout = timeout
      @poll_interval = poll_interval
      @recent = {}
    end

    def verify_created!(plan, state_path)
      # Only the immediately following stage can retry a read-after-write disagreement.
      @recent = {}
      created = Array(plan["resource_changes"]).filter_map do |resource|
        next unless resource["mode"] == "managed" && COLLECTIONS.key?(resource["type"]) &&
                    resource.dig("change", "actions")&.include?("create")

        resource.fetch("address")
      end
      return if created.empty?

      endpoints = state_endpoints(state_path)
      identities = created.to_h do |address|
        [address, endpoints.fetch(address) { raise "Created database resource missing from state: #{address}" }]
      end
      pending = identities.dup
      last_status = {}
      deadline = monotonic_time + @timeout
      until pending.empty?
        pending.delete_if do |address, endpoint|
          status = last_status[address] = request_status(endpoint)
          next true if status == 200
          next false if transient_visibility?(status)

          raise "DigitalOcean visibility check for #{address} failed: #{describe_status(status)}"
        end
        break if pending.empty?

        remaining = deadline - monotonic_time
        if remaining <= 0
          status_summary = pending.keys.map { |address| "#{address}: #{describe_status(last_status[address])}" }
          raise "Timed out waiting for DigitalOcean database resources: #{status_summary.join(', ')}"
        end

        sleep([@poll_interval, remaining].min)
      end
      @recent = identities
      puts "Verified API visibility for #{created.size} newly created database resource(s)."
    end

    def recent?(addresses, state_path)
      return false unless (addresses - @recent.keys).empty?

      current = state_endpoints(state_path)
      addresses.all? { |address| current[address] == @recent.fetch(address) }
    end

    def visible_again?(addresses, attempt:)
      # Check the whole set on each pass. A previous 200 may itself have been transient.
      visible = true
      addresses.each do |address|
        status = request_status(@recent.fetch(address))
        label = address.sub(/\[".*/, "[redacted]")
        warn "Database refresh attempt #{attempt}: #{label} returned #{describe_status(status)}."
        next if status == 200

        unless transient_visibility?(status)
          raise "DigitalOcean visibility check for #{label} failed: #{describe_status(status)}"
        end

        visible = false
      end
      visible
    end

    private

    def state_endpoints(state_path)
      state = JSON.parse(state_path.read)
      state.fetch("resources", []).each_with_object({}) do |resource, endpoints|
        collection = COLLECTIONS[resource["type"]]
        next unless collection && resource["mode"] == "managed"

        prefix = [resource["module"], resource.fetch("type"), resource.fetch("name")].compact.join(".")
        resource.fetch("instances").each do |instance|
          next if instance["deposed"]

          index = instance["index_key"]
          address = index.nil? ? prefix : "#{prefix}[#{JSON.generate(index)}]"
          attributes = instance.fetch("attributes")
          cluster = attributes.fetch("cluster_id")
          name = attributes.fetch("name")
          unless cluster.to_s.match?(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i) && !name.to_s.empty?
            raise "Invalid database resource identity in state: #{address}"
          end

          encoded_name = URI.encode_www_form_component(name).gsub("+", "%20")
          endpoints[address] = "/v2/databases/#{cluster}/#{collection}/#{encoded_name}"
        end
      end
    rescue JSON::ParserError
      raise "Unable to parse state for the DigitalOcean database visibility check"
    end

    def request_status(endpoint)
      request = Net::HTTP::Get.new(endpoint)
      request["Authorization"] = "Bearer #{@token}"
      response = @http_client.start("api.digitalocean.com", 443, use_ssl: true, open_timeout: 5, read_timeout: 5) do |http|
        http.request(request)
      end
      response.code.to_i
    rescue IOError, SystemCallError, SocketError, Timeout::Error
      nil
    end

    def transient_visibility?(status)
      status.nil? || [404, 408, 429].include?(status) || status >= 500
    end

    def describe_status(status)
      return "request unavailable" unless status
      return "HTTP 200 (resource exists)" if status == 200
      return "HTTP 404 (resource not visible)" if status == 404

      "HTTP #{status}"
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
