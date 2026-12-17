# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../ci/digitalocean_network_allocator"
require_relative "../ci/network_lease"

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

  def allocator(vpcs:, clusters:, lease: nil, parallel_engine: nil)
    responses = {
      "/v2/vpcs?per_page=200&page=1" => vpcs,
      "/v2/kubernetes/clusters?per_page=200&page=1" => clusters.first,
      "/v2/kubernetes/clusters?per_page=200&page=2" => clusters.last
    }
    OPSd::DigitalOceanNetworkAllocator.new(token: "test-token", http_client: FakeHTTP.new(responses), lease:, parallel_engine:)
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

  def lease_for(directory, owner)
    OPSd::NetworkLease.new(directory:, owner: owner.to_s(16).rjust(20, "0"))
  end

  def allocate(lease, vpcs: [], clusters: [])
    allocator(vpcs: { "vpcs" => vpcs }, clusters: [{ "kubernetes_clusters" => clusters }], lease:).allocate({})
  end

  def test_parallel_engines_have_separate_pools_even_before_the_inventory_changes
    assert_raises(ArgumentError) { allocator(vpcs: {}, clusters: [], parallel_engine: "terraform") }
    Dir.mktmpdir do |directory|
      pools = OPSd::DigitalOceanNetworkAllocator::PARALLEL_POOLS
      refute pools.fetch("terraform").to_range.overlap?(pools.fetch("tofu").to_range)
      pools.each_with_index do |(engine, pool), index|
        lease = lease_for(directory, index)
        client = allocator(vpcs: { "vpcs" => [] }, clusters: [{ "kubernetes_clusters" => [] }],
                           lease:, parallel_engine: engine)
        capture_io { client.allocate({}).each_value { |cidr| assert pool.include?(IPAddr.new(cidr)) } }
      end
    end
  end

  def test_simultaneous_workers_with_identical_inventory_never_share_ranges
    Dir.mktmpdir do |directory|
      leases = 8.times.map { |index| lease_for(directory, index) }
      ready = Queue.new
      start = Queue.new
      networks = nil
      capture_io do
        workers = leases.map do |lease|
          Thread.new do
            ready << true
            start.pop
            allocate(lease)
          end
        end
        leases.size.times { ready.pop }
        leases.size.times { start << true }
        networks = workers.map(&:value)
      end

      ranges = networks.flat_map(&:values).map { |cidr| IPAddr.new(cidr) }
      assert_equal 24, ranges.length
      ranges.combination(2) { |a, b| refute a.include?(b) || b.include?(a) }
      leases.first.release!
      assert_equal 7, Dir.children(directory).size
      retry_lease = lease_for(directory, 10)
      capture_io { assert_equal networks.first, allocate(retry_lease) }
      leases.drop(1).each(&:release!)
      assert_equal 1, Dir.children(directory).size
      retry_lease.release!
      assert_empty Dir.children(directory)
    end
  end

  def test_interruption_and_existing_inventory_are_both_respected
    Dir.mktmpdir do |directory|
      capture_io do
        # Simulate a job that disappeared before any resources reached the API.
        allocate(lease_for(directory, 1))
        next_job = lease_for(directory, 2)
        networks = allocate(next_job, vpcs: [{ "ip_range" => "10.130.0.0/20" }],
                            clusters: [{ "service_subnet" => "10.133.0.0/19" }])
        assert_equal "10.134.0.0/16", networks.fetch("cluster_subnet")
        next_job.release!
      end
      assert_equal ["10.128.0.0-15"], Dir.children(directory)
    end
  end

  def test_does_not_remove_a_reassigned_slot
    Dir.mktmpdir do |directory|
      job = lease_for(directory, 1)
      capture_io { allocate(job) }
      marker = Dir.glob(File.join(directory, "*", "*")).fetch(0)
      File.rename(marker, "#{marker}-another-owner")
      assert_raises(Errno::ENOENT) { job.release! }
      assert File.exist?("#{marker}-another-owner")
    end
  end

  def test_exhaustion_and_missing_mount_fail_closed
    Dir.mktmpdir do |directory|
      assert_raises(ArgumentError) { lease_for(File.join(directory, "absent"), 1) }
      assert_raises(ArgumentError) { lease_for(".", 1) }
      capture_io { 32.times { |index| allocate(lease_for(directory, index)) } }
      error = assert_raises(RuntimeError) { allocate(lease_for(directory, 33)) }
      assert_match(/No available .* lease/, error.message)
      assert_equal 32, Dir.children(directory).length
    end
  end
end
