# frozen_string_literal: true

require "fileutils"
require "ipaddr"
require "open3"
require "socket"
require "tmpdir"
require "uri"
require "yaml"

module OPSd
  class BastionAccess
    BOOT_TIMEOUT = 180

    def initialize(cidr:)
      unless cidr.match?(%r{/32\z}) && IPAddr.new(cidr).ipv4?
        raise "Set OPSD_BASTION_SSH_CIDR to the runner's public IPv4 address with a /32 suffix"
      end

      @cidr = cidr
      # OpenSSH's Unix control socket path has a short platform-dependent limit.
      @directory = Dir.mktmpdir("opsd-ssh-", "/tmp")
      @key = File.join(@directory, "key")
      @socket = File.join(@directory, "control")
    rescue IPAddr::InvalidAddressError
      raise "Set OPSD_BASTION_SSH_CIDR to the runner's public IPv4 address with a /32 suffix"
    end

    def manifest_values
      _, _, status = Open3.capture3("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", @key)
      raise "Unable to generate a temporary bastion SSH key" unless status.success?

      {
        "ssh_allow_cidrs" => [@cidr],
        "authorized_keys" => [{ "key" => File.read("#{@key}.pub").strip, "description" => "OPSd CI" }]
      }
    end

    def connect(ip:, user:, kubeconfig:, context:, guide:)
      unless IPAddr.new(ip).ipv4? && user.match?(/\A[a-z_][a-z0-9_-]*\z/)
        raise "Invalid bastion IP or SSH user"
      end
      verify_guide(guide, user)
      config = YAML.safe_load_file(kubeconfig)
      entry = config.fetch("contexts").find { |item| item.fetch("name") == context }
      cluster_name = entry.fetch("context").fetch("cluster")
      cluster = config.fetch("clusters").find { |item| item.fetch("name") == cluster_name }.fetch("cluster")
      endpoint = URI(cluster.fetch("server"))
      unless endpoint.is_a?(URI::HTTPS) && endpoint.port == 443 && endpoint.host&.match?(/\A[a-z0-9.-]+\z/i)
        raise "Expected a DOKS HTTPS API endpoint on port 443"
      end

      port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
      @destination = ["-l", user, ip]
      start_tunnel("127.0.0.1:#{port}:#{endpoint.host}:443")
      cluster["server"] = "https://127.0.0.1:#{port}"
      cluster["tls-server-name"] = endpoint.host
      File.write(kubeconfig, YAML.dump(config))
    end

    def close
      return if @directory.nil?

      if File.socket?(@socket)
        _, _, status = Open3.capture3("ssh", "-F", File::NULL, "-S", @socket, "-O", "exit", *@destination)
        warn "Unable to close the bastion SSH tunnel" unless status.success?
      end
    ensure
      FileUtils.remove_entry(@directory) if @directory && File.directory?(@directory)
      @directory = nil
    end

    def forward_port(host, port)
      raise "Invalid private Gateway forwarding target" unless host.match?(/\A[a-z0-9.-]+\z/i) && port == 443

      local_port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
      _, _, status = Open3.capture3(
        "ssh", "-F", File::NULL, "-S", @socket, "-O", "forward", "-o", "ExitOnForwardFailure=yes",
        "-L", "127.0.0.1:#{local_port}:#{host}:#{port}", *@destination
      )
      raise "Unable to forward HTTPS to the private Gateway" unless status.success?

      local_port
    end

    private

    def verify_guide(path, user)
      guide = File.read(path)
      expected = [
        'tofu output -raw bastion_ip_address', 'ssh -N -L 6443:${CLUSTER_HOST}:443',
        "#{user}@${BASTION_IP}", "https://127.0.0.1:6443", "tls-server-name",
        "Host opsd-bastion", "ProxyJump opsd-bastion", "does not receive a kubeconfig"
      ]
      missing = expected.reject { |line| guide.include?(line) }
      raise "Generated bastion guide is missing: #{missing.join(', ')}" unless missing.empty?
    end

    def start_tunnel(forward)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + BOOT_TIMEOUT
      error_log = File.join(@directory, "ssh.log")
      known_hosts = File.join(@directory, "known_hosts")
      # Trust the first host key of this disposable Droplet and pin it for the rest of the run.
      command = [
        "ssh", "-F", File::NULL, "-fNT", "-M", "-S", @socket, "-i", @key,
        "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
        "-o", "ForwardAgent=no", "-o", "ConnectTimeout=5", "-o", "ExitOnForwardFailure=yes",
        "-o", "ServerAliveInterval=30",
        "-o", "StrictHostKeyChecking=accept-new", "-o", "UserKnownHostsFile=#{known_hosts}",
        "-o", "GlobalKnownHostsFile=#{File::NULL}", "-L", forward, *@destination
      ]
      loop do
        pid = Process.spawn(*command, in: File::NULL, out: File::NULL, err: error_log)
        _, status = Process.wait2(pid)
        return if status.success?

        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise "Unable to establish the bastion SSH tunnel: #{File.read(error_log).strip}"
        end
        sleep(5)
      end
    end
  end
end
