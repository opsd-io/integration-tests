# frozen_string_literal: true

require "ipaddr"
require "json"
require "net/http"

module OPSd
  class DigitalOceanNetworkAllocator
    API_HOST = "api.digitalocean.com"
    # Inventory the team before assigning ranges from this private test pool.
    TEST_POOL = IPAddr.new("10.128.0.0/10")

    # Keep the two engines apart even if a runner sees a stale mount.
    PARALLEL_POOLS = {
      "terraform" => IPAddr.new("10.128.0.0/11"),
      "tofu" => IPAddr.new("10.160.0.0/11")
    }.freeze

    def initialize(token:, http_client: Net::HTTP, lease: nil, parallel_engine: nil)
      raise ArgumentError, "A DigitalOcean token is required to allocate test networking" if token.to_s.empty?

      raise ArgumentError, "Parallel allocation requires a network lease" if parallel_engine && !lease

      @pool = parallel_engine ? PARALLEL_POOLS.fetch(parallel_engine) : TEST_POOL
      @token = token
      @http_client = http_client
      @lease = lease
    end

    def allocate(config)
      used = list("vpcs", "vpcs").map { |vpc| vpc.fetch("ip_range") }
      used.concat(list("kubernetes/clusters", "kubernetes_clusters").flat_map do |cluster|
        cluster.values_at("cluster_subnet", "service_subnet")
      end)
      used << config["vpc_ip_range"] if config["create_vpc"] == false
      used = used.compact.reject(&:empty?).map { |cidr| IPAddr.new(cidr) }

      # A /15 holds a pod /16 plus separate service /19 and VPC /20.
      # Claim the entire block before deriving any of the three ranges.
      pool = @lease ? claim_pool(used) : @pool
      overrides = {
        "cluster_subnet" => reserve(pool, used, 16),
        "service_subnet" => reserve(pool, used, 19)
      }
      overrides["vpc_ip_range"] = reserve(pool, used, 20) unless config["create_vpc"] == false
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

    def claim_pool(used)
      each_free_network(@pool, used, 15) do |network|
        return network if @lease.claim(network)
      end
      raise "No available /15 test network lease"
    end

    def reserve(pool, used, prefix)
      each_free_network(pool, used, prefix) do |candidate|
        used << candidate
        return "#{candidate}/#{prefix}"
      end
      raise "No available /#{prefix} test network in #{pool}/#{pool.prefix}"
    end

    def each_free_network(network_pool, used, prefix)
      pool = network_pool.to_range
      block_size = 1 << (32 - prefix)
      pool.begin.to_i.step(pool.end.to_i, block_size) do |address|
        candidate = IPAddr.new(address, Socket::AF_INET).mask(prefix)
        next if used.any? { |network| network.include?(candidate) || candidate.include?(network) }

        yield candidate
      end
    end
  end
end
