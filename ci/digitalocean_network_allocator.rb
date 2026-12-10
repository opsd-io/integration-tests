# frozen_string_literal: true

require "ipaddr"
require "json"
require "net/http"

module OPSd
  class DigitalOceanNetworkAllocator
    API_HOST = "api.digitalocean.com"
    # Inventory the team before assigning ranges from this private test pool.
    TEST_POOL = IPAddr.new("10.128.0.0/10")

    def initialize(token:, http_client: Net::HTTP)
      raise ArgumentError, "A DigitalOcean token is required to allocate test networking" if token.to_s.empty?

      @token = token
      @http_client = http_client
    end

    def allocate(config)
      used = list("vpcs", "vpcs").map { |vpc| vpc.fetch("ip_range") }
      used.concat(list("kubernetes/clusters", "kubernetes_clusters").flat_map do |cluster|
        cluster.values_at("cluster_subnet", "service_subnet")
      end)
      used << config["vpc_ip_range"] if config["create_vpc"] == false
      used = used.compact.reject(&:empty?).map { |cidr| IPAddr.new(cidr) }

      overrides = {
        "cluster_subnet" => reserve(used, 16),
        "service_subnet" => reserve(used, 19)
      }
      overrides["vpc_ip_range"] = reserve(used, 20) unless config["create_vpc"] == false
      overrides
    end

    private

    def list(resource, key)
      page = 1
      items = []
      loop do
        request = Net::HTTP::Get.new("/v2/#{resource}?per_page=200&page=#{page}")
        request["Authorization"] = "Bearer #{@token}"
        response = @http_client.start(API_HOST, 443, use_ssl: true, open_timeout: 10, read_timeout: 20) do |http|
          http.request(request)
        end
        unless response.is_a?(Net::HTTPSuccess)
          raise "Unable to inventory DigitalOcean #{resource}: HTTP #{response.code}"
        end

        payload = JSON.parse(response.body)
        items.concat(payload.fetch(key))
        return items unless payload.dig("links", "pages", "next")

        page += 1
      end
    end

    def reserve(used, prefix)
      pool = TEST_POOL.to_range
      block_size = 1 << (32 - prefix)
      pool.begin.to_i.step(pool.end.to_i, block_size) do |address|
        candidate = IPAddr.new(address, Socket::AF_INET).mask(prefix)
        next if used.any? { |network| network.include?(candidate) || candidate.include?(network) }

        used << candidate
        return "#{candidate}/#{prefix}"
      end

      raise "No available /#{prefix} test network in #{TEST_POOL}/#{TEST_POOL.prefix}"
    end
  end
end
