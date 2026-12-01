# frozen_string_literal: true

require "minitest/autorun"

require_relative "../ci/bastion_access"

class BastionAccessTest < Minitest::Test
  def test_refuses_a_broad_runner_ssh_source
    assert_raises(RuntimeError) { OPSd::BastionAccess.new(cidr: "0.0.0.0/0") }
  end

  def test_preserves_credentials_and_tls_name_on_the_runner
    bastion = TestBastion.new(cidr: "198.51.100.9/32")
    Dir.mktmpdir do |directory|
      config = File.join(directory, "kubeconfig")
      File.open(config, "w", 0o600) do |file|
        file.write(<<~YAML)
          contexts:
            - name: test
              context: {cluster: test, user: test}
          clusters:
            - name: test
              cluster: {server: https://test.k8s.ondigitalocean.com, certificate-authority-data: test-ca}
          users:
            - name: test
              user: {token: test-token}
        YAML
      end
      guide = File.join(directory, "bastion-access.md")
      File.write(guide, <<~'MARKDOWN')
        tofu output -raw bastion_ip_address
        ssh -N -L 6443:${CLUSTER_HOST}:443 bastion@${BASTION_IP}
        https://127.0.0.1:6443 tls-server-name
        Host opsd-bastion
        ProxyJump opsd-bastion
        The bastion does not receive a kubeconfig.
      MARKDOWN

      bastion.connect(ip: "198.51.100.1", user: "bastion", kubeconfig: config, context: "test", guide:)
      assert_match(/\A127\.0\.0\.1:\d+:test\.k8s\.ondigitalocean\.com:443\z/, bastion.forward)
      updated = YAML.safe_load_file(config)
      cluster = updated.fetch("clusters").first.fetch("cluster")
      assert_equal "https://127.0.0.1:#{bastion.forward.split(':')[1]}", cluster.fetch("server")
      assert_equal "test.k8s.ondigitalocean.com", cluster.fetch("tls-server-name")
      assert_equal "test-ca", cluster.fetch("certificate-authority-data")
      assert_equal "test-token", updated.fetch("users").first.dig("user", "token")
      assert_equal 0o600, File.stat(config).mode & 0o777
    end
  ensure
    bastion&.close
  end

  class TestBastion < OPSd::BastionAccess
    attr_reader :forward

    private

    def start_tunnel(forward)
      @forward = forward
    end
  end
end
