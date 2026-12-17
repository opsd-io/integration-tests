# frozen_string_literal: true

require "json"
require "net/http"
require "timeout"
require_relative "lifecycle_plan"

module OPSd
  class DigitalOceanKubernetesUpgrade
    Selection = Data.define(:source, :target)
    Changed = Class.new(StandardError)
    Unavailable = Class.new(StandardError)
    DELAYS = [2, 4, 8].freeze
    VERSION = /\A(\d+)\.(\d+)\.(\d+)-do\.(\d+)\z/

    def initialize(token:, state_path:, catalog_target:, http_client: Net::HTTP)
      @token = token
      @http_client = http_client
      @id = JSON.parse(state_path.read).dig("outputs", "cluster_id", "value")
      unless @id.is_a?(String) && @id.match?(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i)
        raise "Invalid DOKS cluster ID in lifecycle state"
      end

      @series = version_key(catalog_target).first(2)
    end

    def select!
      @selection = poll
      puts "DOKS upgrade verified against the running cluster: #{@selection.source} -> #{@selection.target}"
      @selection.target
    end

    def verify_plan!(plan)
      raise Changed, "DOKS upgrade path changed during planning" unless poll == @selection

      upgrade = LifecyclePlan::DoksUpgrade.from_plan(plan)
      return if upgrade && upgrade.id == @id && upgrade.source == @selection.source && upgrade.version == @selection.target

      raise "Expected an in-place DOKS update matching the verified cluster and upgrade path"
    end

    private

    def poll
      Timeout.timeout(45) do
        attempt = 0
        begin
          read_path
        rescue Unavailable, Net::OpenTimeout, Net::ReadTimeout, EOFError, Errno::ECONNRESET => error
          reason = error.is_a?(Unavailable) ? error.message : "transient connection failure"
          delay = DELAYS[attempt]
          raise "No supported DOKS upgrade confirmed after #{attempt + 1} reads (#{reason})" unless delay

          warn "DOKS upgrade check: #{reason}. Retrying in #{delay}s."
          sleep(delay)
          attempt += 1
          retry
        end
      end
    rescue Timeout::Error
      raise "Timed out checking the DOKS upgrade path"
    end

    def read_path
      cluster = get.fetch("kubernetes_cluster")
      raise "Unexpected DOKS cluster identity" unless cluster.is_a?(Hash) && cluster["id"] == @id
      raise Unavailable, "cluster is not running" unless cluster.dig("status", "state") == "running"

      source = cluster.fetch("version")
      current = version_key(source)
      versions = get("/upgrades").fetch("available_upgrade_versions")
      # DigitalOcean returns null when the cluster has no upgrades. A newly
      # provisioned cluster can also take time to expose the intended series.
      raise "Invalid DOKS upgrade list" unless versions.nil? || versions.is_a?(Array)

      candidates = Array(versions).filter_map do |entry|
        next unless entry.is_a?(Hash)

        slug = entry["slug"]
        next unless slug.is_a?(String) && VERSION.match?(slug)

        key = version_key(slug)
        slug if key.first(2) == @series && (key <=> current).positive?
      end
      target = candidates.max_by { |slug| version_key(slug) }
      raise Unavailable, "no newer version offered in #{@series.join('.')}" unless target

      Selection.new(source, target)
    rescue KeyError, TypeError, JSON::ParserError
      raise "Invalid DOKS upgrade API response", cause: nil
    end

    def version_key(slug)
      match = VERSION.match(slug) if slug.is_a?(String)
      raise "Invalid DOKS version" unless match

      match.captures.map(&:to_i)
    end

    def get(suffix = "")
      request = Net::HTTP::Get.new("/v2/kubernetes/clusters/#{@id}#{suffix}")
      request["Authorization"] = "Bearer #{@token}"
      response = @http_client.start("api.digitalocean.com", 443, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
        http.request(request)
      end
      case response.code.to_i
      when 200
        data = JSON.parse(response.body)
        raise "Invalid DOKS response" unless data.is_a?(Hash)

        data
      when 404, 429, 500..599 then raise Unavailable, "HTTP #{response.code}"
      else raise "DOKS upgrade check failed (HTTP #{response.code})"
      end
    end
  end
end
