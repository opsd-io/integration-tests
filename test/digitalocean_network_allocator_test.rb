# frozen_string_literal: true

require "minitest/autorun"
require_relative "../ci/digitalocean_network_allocator"

class DigitalOceanNetworkAllocatorTest < Minitest::Test
  class FakeHTTP
    def initialize(responses)
      @responses = responses
    end

    def start(_host, _port, **_options)
      yield self
    end

    def request(request)
      payload = @responses.fetch(request.path)
      response = payload ? Net::HTTPOK.new("1.1", "200", "OK") : Net::HTTPForbidden.new("1.1", "403", "Forbidden")
      response.define_singleton_method(:body) { JSON.generate(payload) }
      response
    end
  end

  def allocator(vpcs:, clusters:)
    responses = {
      "/v2/vpcs?per_page=200&page=1" => vpcs,
      "/v2/kubernetes/clusters?per_page=200&page=1" => clusters.first,
      "/v2/kubernetes/clusters?per_page=200&page=2" => clusters.last
    }
    OPSd::DigitalOceanNetworkAllocator.new(token: "test-token", http_client: FakeHTTP.new(responses))
  end

  def test_reserves_networks_outside_existing_vpcs_and_all_cluster_pages
    client = allocator(
      vpcs: { "vpcs" => [{ "ip_range" => "10.128.0.0/15" }] },
      clusters: [
        { "links" => { "pages" => { "next" => "page-2" } }, "kubernetes_clusters" => [] },
        { "kubernetes_clusters" => [{ "cluster_subnet" => "10.130.0.0/16", "service_subnet" => "10.131.0.0/19" }] }
      ]
    )

    assert_equal({
      "cluster_subnet" => "10.132.0.0/16",
      "service_subnet" => "10.131.32.0/19",
      "vpc_ip_range" => "10.131.64.0/20"
    }, client.allocate({}))
  end

  def test_reuses_an_explicit_existing_vpc_without_allocating_a_new_one
    client = allocator(vpcs: { "vpcs" => [] }, clusters: [{ "kubernetes_clusters" => [] }])

    assert_equal({
      "cluster_subnet" => "10.129.0.0/16",
      "service_subnet" => "10.128.32.0/19"
    }, client.allocate("create_vpc" => false, "vpc_ip_range" => "10.128.0.0/20"))
  end

  def test_refuses_to_guess_when_inventory_is_unavailable
    client = allocator(vpcs: nil, clusters: [])

    error = assert_raises(RuntimeError) { client.allocate({}) }
    assert_match(/inventory DigitalOcean vpcs: HTTP 403/, error.message)
  end

  def test_fails_when_the_test_pool_has_no_free_pod_network
    client = allocator(
      vpcs: { "vpcs" => [{ "ip_range" => "10.128.0.0/10" }] },
      clusters: [{ "kubernetes_clusters" => [] }]
    )

    error = assert_raises(RuntimeError) { client.allocate({}) }
    assert_match(%r{No available /16 test network}, error.message)
  end
end
