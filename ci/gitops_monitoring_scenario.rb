# frozen_string_literal: true

require "base64"
require "digest"
require "json"
require "net/http"
require "open3"
require "pathname"
require "rbconfig"
require "securerandom"
require "tmpdir"
require "uri"
require "yaml"

require_relative "monitoring_persistence"
require_relative "observability_probes"
require_relative "platform_capability_probes"

module OPSd
  class GitOpsMonitoringScenario
    NAMESPACE = "monitoring"
    GRAFANA_OPERATOR = "platform-operator"
    SYNC_TIMEOUT = 600
    RESTART_TIMEOUT = 180
    HELLO_WEB_PATH = "layers/40-applications/hello-web.yaml"
    HELLO_WEB_INITIAL = "Hello from OPSd v1"
    HELLO_WEB_UPDATED = "Hello from OPSd v2"
    def initialize(rendered:, manifest_path:, iac_tool:, environment:, opsd:, repository:, read_key:, bastion: nil, dns_token: nil,
                   before_cleanup: nil)
      @rendered = Pathname(rendered)
      @manifest_path = manifest_path.to_s
      @iac_tool = iac_tool
      @environment = environment
      @opsd = opsd
      @repository = repository
      @read_key = read_key
      @bastion = bastion
      @dns_token = dns_token
      @before_cleanup = before_cleanup
    end

    def run
      Dir.mktmpdir("opsd-monitoring-client-") do |directory|
        kubeconfig = File.join(directory, "kubeconfig")
        # IaC's sensitive output goes directly to the private kubeconfig file.
        File.open(kubeconfig, "w", 0o600) do |file|
          file.write(run!(@environment, @iac_tool, "output", "-raw", "kubeconfig_raw"))
        end
        install_kubectl(directory)
        @cluster_env = @environment.merge(
          "KUBECONFIG" => kubeconfig, "PATH" => [directory, @environment.fetch("PATH")].join(File::PATH_SEPARATOR),
          "OPSD_ARGOCD_REPO_USERNAME" => nil, "OPSD_ARGOCD_REPO_PASSWORD" => nil,
          "OPSD_ARGOCD_REPO_SSH_PRIVATE_KEY" => nil
        )
        context = run!(@cluster_env, "kubectl", "config", "current-context").strip
        raise "The test kubeconfig has no active context" if context.empty?

        connect_through_bastion(kubeconfig, context) if @bastion
        @context = context
        run_gitops_test
      rescue StandardError
        report_diagnostics
        raise
      ensure
        begin
          begin
            @before_cleanup&.call
          ensure
            clean_up_after_test if @context
          end
        ensure
          @bastion&.close
        end
      end
    end

    private

    def connect_through_bastion(kubeconfig, context)
      ip = run!(@environment, @iac_tool, "output", "-raw", "bastion_ip_address").strip
      user = run!(@environment, @iac_tool, "output", "-raw", "bastion_user").strip
      @bastion.connect(ip:, user:, kubeconfig:, context:, guide: @rendered.join("bastion-access.md"))
      puts "Checking Kubernetes API access over the bastion SSH tunnel"
      run!(@cluster_env, "kubectl", "--context", context, "get", "namespace", "kube-system", "--request-timeout=30s")
    end

    def install_kubectl(directory)
      version = run!(@environment, @iac_tool, "output", "-raw", "cluster_version")[/\A\d+\.\d+\.\d+/]
      raise "Cannot determine kubectl version from the DOKS output" unless version

      os = RbConfig::CONFIG.fetch("host_os")[/linux|darwin/]
      arch = { "x86_64" => "amd64", "arm64" => "arm64", "aarch64" => "arm64" }[RbConfig::CONFIG.fetch("host_cpu")]
      raise "Unsupported kubectl platform" unless os && arch

      url = "https://dl.k8s.io/release/v#{version}/bin/#{os}/#{arch}/kubectl"
      binary = File.join(directory, "kubectl")
      curl = %w[curl --fail --silent --show-error --location --max-time 120]
      expected = run!(@environment, *curl, "#{url}.sha256").strip
      run!(@environment, *curl, "--output", binary, url)
      raise "kubectl checksum mismatch" unless Digest::SHA256.file(binary).hexdigest == expected

      File.chmod(0o755, binary)
    end

    def run_gitops_test
      manifest = YAML.load_file(@manifest_path)
      repo = manifest.dig("spec", "compute_groups", 0, "delivery", "source", "github")
      unless repo && repo.values_at("repository_url", "revision") == [@repository.ssh_url, @repository.branch]
        raise "Monitoring scenario must use its private GitOps test branch"
      end

      environment_path = repo.fetch("environment_path")
      hello_web = File.read(File.join(__dir__, "fixtures", "hello-web.yaml"))
      @rendered.join(HELLO_WEB_PATH).write(hello_web)
      @repository.publish(layers: @rendered.join("layers"), environment_path:)
      puts "Installing Argo CD with OPSd bootstrap"
      bootstrap_env = @cluster_env.merge("OPSD_ARGOCD_REPO_SSH_PRIVATE_KEY" => @read_key)
      run!(bootstrap_env, @opsd, "bootstrap", "--context", @context, "--manifest", @manifest_path)
      values = monitoring_values
      @alertmanager = values["alertmanager"]
      grafana = values["grafana"] if values.dig("grafana", "route", "main", "enabled") == true
      create(namespace(NAMESPACE)) if grafana
      credentials = prepare_grafana_operator(manifest) unless grafana
      prepare_gateway_dns if @dns_token
      @platform = PlatformCapabilityProbes.new(
        rendered: @rendered, kubectl: method(:kubectl), monitoring_cluster: monitoring_cluster, bastion: @bastion
      )
      seed_root_application
      wait_for_applications(@repository.revision)
      verify_hello_web(HELLO_WEB_INITIAL)
      @repository.replace_file(File.join(environment_path, HELLO_WEB_PATH), hello_web.sub(HELLO_WEB_INITIAL, HELLO_WEB_UPDATED))
      wait_for_applications(@repository.revision)
      verify_hello_web(HELLO_WEB_UPDATED)
      @platform.run
      credentials = verify_public_grafana(grafana) if grafana
      verify_persistence(credentials)
    end

    def clean_up_after_test
      # Stop GitOps first and leave CSI enough time to remove the test volumes.
      prior_failure = $!
      clean_up_cluster
    rescue StandardError => error
      raise unless prior_failure

      warn "Monitoring cleanup failed: #{error.message}"
    end

    def report_diagnostics
      commands = [
        %w[get nodes],
        %w[get pods -A],
        %w[get pvc -n monitoring],
        %w[-n argocd get applications.argoproj.io],
        %w[get events -A --field-selector type=Warning -o custom-columns=NAMESPACE:.metadata.namespace,OBJECT:.involvedObject.name,REASON:.reason,COUNT:.count]
      ]
      # Use resource summaries rather than dumping manifests or Secret data.
      commands.each do |command|
        break if @context.to_s.empty?

        warn "Diagnostics: kubectl #{command.join(' ')}"
        warn kubectl(*command, "--request-timeout=10s")
      rescue StandardError => error
        warn "Kubernetes diagnostics unavailable (#{error.class})"
      end
      report_doks_status
    end

    def report_doks_status
      token = ENV["DIGITALOCEAN_TOKEN"] || ENV["TF_VAR_digitalocean_token"]
      return if token.to_s.empty?

      cluster_id = run!(@environment, @iac_tool, "output", "-raw", "cluster_id").strip
      raise "Invalid DOKS cluster ID" unless cluster_id.match?(/\A[0-9a-f-]{36}\z/i)

      url = URI("https://api.digitalocean.com/v2/kubernetes/clusters/#{cluster_id}")
      request = Net::HTTP::Get.new(url)
      request["Authorization"] = "Bearer #{token}"
      response = Net::HTTP.start(url.hostname, url.port, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
        http.request(request)
      end
      unless response.is_a?(Net::HTTPSuccess)
        warn "DOKS diagnostics returned HTTP #{response.code}"
        return
      end

      cluster = JSON.parse(response.body).fetch("kubernetes_cluster")
      warn "DOKS cluster state: #{cluster.dig('status', 'state')}"
      cluster.fetch("node_pools").each do |pool|
        states = pool.fetch("nodes").map { |node| node.dig("status", "state") }.tally
        warn "DOKS node pool #{pool.fetch('name')}: #{states}"
      end
    rescue StandardError => error
      warn "DOKS diagnostics unavailable (#{error.class})"
    end

    def prepare_grafana_operator(manifest)
      secret = manifest.dig("spec", "layers", "monitoring", "components", "kube-prometheus-stack", "values", "grafana", "admin", "existingSecret")
      raise "Monitoring scenario requires an existingSecret name for Grafana" if secret.to_s.empty?

      password = SecureRandom.hex(24)
      create(namespace(NAMESPACE), {
        "apiVersion" => "v1", "kind" => "Secret", "type" => "Opaque",
        "metadata" => { "namespace" => NAMESPACE, "name" => secret },
        "stringData" => { "admin-user" => GRAFANA_OPERATOR, "admin-password" => password }
      })
      [GRAFANA_OPERATOR, password]
    end

    def monitoring_values
      path = @rendered.join("layers/20-monitoring/kube-prometheus-stack.yaml")
      return {} unless path.file?

      YAML.safe_load_file(path).dig("spec", "source", "helm", "valuesObject") || {}
    end

    def verify_public_grafana(grafana)
      admin = grafana.fetch("admin")
      name = admin.fetch("existingSecret")
      secret = JSON.parse(kubectl("-n", NAMESPACE, "get", "secret", name, "-o", "json"))
      owner = Array(secret.dig("metadata", "ownerReferences")).find do |reference|
        reference["kind"] == "ExternalSecret" && reference["apiVersion"].start_with?("external-secrets.io/")
      end
      raise "Grafana credentials must be owned by an ExternalSecret" unless owner

      external = JSON.parse(kubectl("-n", NAMESPACE, "get", "externalsecret", owner.fetch("name"), "-o", "json"))
      ready = Array(external.dig("status", "conditions")).any? { |condition| condition.values_at("type", "status") == %w[Ready True] }
      raise "Grafana ExternalSecret is not ready" unless ready && external.dig("metadata", "uid") == owner["uid"]

      login = Base64.strict_decode64(secret.fetch("data").fetch(admin.fetch("userKey", "admin-user")))
      password = Base64.strict_decode64(secret.fetch("data").fetch(admin.fetch("passwordKey", "admin-password")))
      endpoint = URI(grafana.dig("grafana.ini", "server", "root_url"))
      unless endpoint.is_a?(URI::HTTPS) && endpoint.userinfo.nil? &&
             grafana.dig("route", "main", "hostnames") == [endpoint.host]
        raise "Public Grafana must use its configured HTTPS route hostname"
      end

      credentials = [login, password]
      api = MonitoringAPI.new(endpoint.port, hostname: endpoint.host, tls: true)
      user = api.request("GET", "#{endpoint.path.delete_suffix('/')}/api/user", basic_auth: credentials)
      raise "Grafana did not authenticate the ExternalSecret operator" unless user.fetch("login") == login

      puts "Verified Grafana operator login through its public HTTPS endpoint."
      credentials
    end

    def seed_root_application
      root = @rendered.join("layers", "00-bootstrap", "argocd")
      kubectl("apply", "-f", root.join("projects", "bootstrap.yaml").to_s, "-f", root.join("root-application.yaml").to_s)
    end

    def prepare_gateway_dns
      issuer = YAML.safe_load_file(@rendered.join("layers/10-infrastructure/gateways/certificates/cluster-issuer.yaml"))
      reference = issuer.dig("spec", "acme", "solvers", 0, "dns01", "digitalocean", "tokenSecretRef")
      create(namespace("cert-manager"), {
        "apiVersion" => "v1", "kind" => "Secret", "type" => "Opaque",
        "metadata" => { "namespace" => "cert-manager", "name" => reference.fetch("name") },
        "stringData" => { reference.fetch("key") => @dns_token }
      })
    end

    def wait_for_applications(revision)
      root_name = YAML.load_file(@rendered.join("layers/00-bootstrap/argocd/root-application.yaml")).dig("metadata", "name")
      expected = @rendered.glob("layers/**/*.yaml").filter_map do |path|
        application = YAML.load_file(path)
        application.dig("metadata", "name") if application.is_a?(Hash) && application["kind"] == "Application"
      end.uniq.sort
      application = YAML.load_file(@rendered.join("layers/00-bootstrap/argocd/applications/applications.yaml"))
      application_name = application.fetch("metadata").fetch("name")
      unless expected.include?(root_name) && expected.include?(application_name)
        raise "The GitOps render did not produce the root and workload Applications"
      end

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SYNC_TIMEOUT
      loop do
        apps = JSON.parse(kubectl("-n", "argocd", "get", "applications.argoproj.io", "-o", "json", "--request-timeout=10s")).fetch("items")
        status = apps.to_h { |app| [app.fetch("metadata").fetch("name"), app.fetch("status", {})] }
        ready = expected.all? do |name|
          app = status.fetch(name, {})
          app.dig("sync", "status") == "Synced" && app.dig("health", "status") == "Healthy"
        end
        revision_ready = [root_name, application_name].all? { |name| status.dig(name, "sync", "revision") == revision }
        return if ready && revision_ready

        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          summary = expected.map do |name|
            app = status.fetch(name, {})
            "#{name}=#{app.dig('sync', 'status') || 'pending'}/#{app.dig('health', 'status') || 'pending'}"
          end
          raise "Argo CD did not sync Git revision #{revision}: #{summary.join(', ')}"
        end
        sleep(5)
      end
    end

    def verify_hello_web(expected)
      kubectl("-n", "default", "rollout", "status", "deployment/hello-web", "--timeout=#{RESTART_TIMEOUT}s")
      response = kubectl("get", "--raw", "/api/v1/namespaces/default/services/hello-web:http/proxy/", "--request-timeout=15s")
      raise "hello-web response did not match #{expected.inspect}" unless response.strip == expected

      puts "Git revision #{@repository.revision} served #{expected.inspect} through hello-web."
    end

    def verify_persistence(credentials)
      cluster = monitoring_cluster
      workload, port = MonitoringPersistence::GRAFANA
      pod = cluster.ready_pod(workload)
      token = cluster.with_api(pod, port) do |api|
        account = api.request("POST", "/api/serviceaccounts", basic_auth: credentials,
                              body: { "name" => "opsd-ci-persistence", "role" => "Admin" })
        api.request("POST", "/api/serviceaccounts/#{account.fetch('id')}/tokens", basic_auth: credentials,
                    body: { "name" => "persistence", "secondsToLive" => 1800 }).fetch("key")
      end
      ObservabilityProbes.new(cluster:, kubectl: method(:kubectl), grafana_token: token, timeout: RESTART_TIMEOUT).run(alertmanager: @alertmanager)
      MonitoringPersistence.new(cluster:, grafana_token: token, timeout: RESTART_TIMEOUT).run
    end

    def monitoring_cluster
      MonitoringCluster.new(context: @context, namespace: NAMESPACE, timeout: RESTART_TIMEOUT, environment: @cluster_env)
    end

    def clean_up_cluster
      kubectl("delete", "namespace", "argocd", "--ignore-not-found", "--timeout=180s")
      begin
        @platform&.clean_up
      ensure
        clean_up_monitoring
      end
    end

    def clean_up_monitoring
      claims = kubectl("-n", NAMESPACE, "get", "pvc", "--ignore-not-found", "-o", "json")
      volumes = claims.empty? ? [] : JSON.parse(claims).fetch("items").filter_map { |claim| claim.dig("spec", "volumeName") }
      kubectl("delete", "namespace", NAMESPACE, "--ignore-not-found", "--timeout=180s")
      kubectl("wait", "--for=delete", "--timeout=180s", *volumes.uniq.map { |name| "pv/#{name}" }) unless volumes.empty?
    end

    def namespace(name)
      { "apiVersion" => "v1", "kind" => "Namespace", "metadata" => { "name" => name } }
    end

    def create(*resources)
      kubectl("create", "-f", "-", input: JSON.generate({ "apiVersion" => "v1", "kind" => "List", "items" => resources }))
    end

    def kubectl(*args, input: nil)
      run!(@cluster_env, "kubectl", "--context", @context, *args, input:)
    end

    def run!(environment, *args, chdir: @rendered, input: nil)
      stdout, stderr, status = Open3.capture3(environment, *args, stdin_data: input.to_s, chdir: chdir.to_s)
      raise "#{args.first} #{args[1]} failed: #{stderr.strip}" unless status.success?

      stdout
    end
  end
end
