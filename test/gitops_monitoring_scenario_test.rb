# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "stringio"
require "yaml"

require_relative "../ci/gitops_monitoring_scenario"
require_relative "../ci/private_gitops_repository"
require_relative "../ci/public_scenario_matrix"

class GitOpsMonitoringScenarioTest < Minitest::Test
  def test_monitoring_runs_once_in_the_private_apply_matrix
    config = YAML.load_file(File.expand_path("../ci/public-compatibility.yaml", __dir__))
    entries = OPSd::PublicScenarioMatrix.expand(config)
    monitoring = entries.select { |entry| entry.fetch("monitoring_persistence") }

    assert_equal 1, monitoring.size
    scenario = monitoring.first
    assert_equal ["apply"], scenario.fetch("execution_modes")
    assert_equal ["tofu"], scenario.fetch("iac_tools")
    assert scenario.fetch("platform_validation")
    assert scenario.dig("manifest_overrides", "components", "infrastructure", "bastion", "enabled")
    assert_equal ["private"], scenario.fetch("expected_gateway_profiles")
    assert scenario.fetch("expected_external_secrets")
    assert scenario.dig("manifest_overrides", "layers", "applications", "enabled")
    assert_equal "environments/integration", scenario.dig("manifest_overrides", "gitops_repository", "environment_path")
    assert_equal false, scenario.dig("metadata", "version_upgrade", "kubernetes")
  end

  def test_private_gitops_is_opt_in_for_apply
    directory = File.expand_path("..", __dir__)
    environment = {
      "OPSD_EXECUTION_MODE" => "apply", "OPSD_CLI_REF" => "a" * 40, "OPSD_MODULES_REF" => "b" * 40
    }
    [false, true].each do |enabled|
      output, error, status = Open3.capture3(environment.merge("OPSD_PRIVATE_GITOPS" => enabled.to_s),
                                            RbConfig.ruby, "scripts/generate_matrix.rb", chdir: directory)
      assert status.success?, error
      names = JSON.parse(output.delete_prefix("matrix=")).fetch("include").map { |entry| entry.fetch("scenario") }
      if enabled
        assert_equal ["digitalocean-monitoring-persistence"], names
      else
        refute_includes names, "digitalocean-monitoring-persistence"
      end
    end
  end

  def test_publishes_and_removes_only_the_run_branch
    Dir.mktmpdir do |directory|
      root = Pathname(directory)
      bare = root.join("remote.git")
      layers = root.join("layers")
      layers.mkpath
      layers.join("example.yaml").write("kind: Application\n")
      git("init", "--bare", bare.to_s)

      publisher = OPSd::PrivateGitOpsRepository.new(repository: "example/platform", token: "test-token", run_id: "1-1")
      publisher.instance_variable_set(:@https_url, bare.to_s)
      publisher.publish(layers:, environment_path: "environments/integration")
      ref = "refs/heads/#{publisher.branch}"
      assert_equal publisher.revision, git("-C", bare.to_s, "rev-parse", ref).strip
      assert_equal "kind: Application\n", git("-C", bare.to_s, "show", "#{ref}:environments/integration/layers/example.yaml")

      first_revision = publisher.revision
      publisher.replace_file("environments/integration/layers/example.yaml", "kind: Service\n")
      refute_equal first_revision, publisher.revision
      assert_equal first_revision, git("-C", bare.to_s, "rev-parse", "#{ref}^").strip
      assert_equal "kind: Service\n", git("-C", bare.to_s, "show", "#{ref}:environments/integration/layers/example.yaml")

      other_commit = git("-C", bare.to_s, "-c", "user.name=Test", "-c", "user.email=ci@example.test", "-c",
                         "commit.gpgsign=false", "commit-tree", "#{ref}^{tree}", "-p", ref, "-m", "New branch owner").strip
      git("-C", bare.to_s, "update-ref", ref, other_commit)
      assert_raises(RuntimeError) { publisher.replace_file("environments/integration/layers/example.yaml", "kind: Pod\n") }
      assert_raises(RuntimeError) { publisher.remove_branch }
      assert_equal other_commit, git("-C", bare.to_s, "rev-parse", ref).strip

      git("-C", bare.to_s, "update-ref", ref, publisher.revision)
      publisher.remove_branch
      publisher.remove_branch
      assert_empty git("-C", bare.to_s, "for-each-ref", "refs/heads")
    end
  end

  def test_bootstraps_syncs_and_verifies_before_cleanup
    with_scenario do |scenario|
      capture_io { scenario.run }

      names = scenario.events
      assert_operator names.index(:publish), :<, names.index(:bootstrap)
      assert_operator names.index(:bootstrap), :<, names.index(:seed)
      assert_operator names.index(:seed), :<, names.index(:wait)
      assert_operator names.index(:wait), :<, names.index(:hello_v1)
      assert_operator names.index(:hello_v1), :<, names.index(:update_git)
      assert_operator names.index(:update_git), :<, names.rindex(:wait)
      assert_operator names.rindex(:wait), :<, names.index(:hello_v2)
      assert_operator names.index(:hello_v2), :<, names.index(:verify)
      assert_operator names.index(:verify), :<, names.index(:capture_resources)
      assert_operator names.index(:capture_resources), :<, names.index(:delete_argocd)
      assert_operator names.index(:verify), :<, names.index(:delete_argocd)
      assert_operator names.index(:delete_argocd), :<, names.index(:delete_monitoring)
      assert_operator names.index(:delete_monitoring), :<, names.index(:wait_for_volume)
    end
  end

  def test_cleans_up_volumes_after_a_failing_probe
    with_scenario(fail_probe: true) do |scenario|
      error = assert_raises(RuntimeError) { capture_io { scenario.run } }

      assert_equal "persistence failed", error.message
      assert_operator scenario.events.index(:diagnostics), :<, scenario.events.index(:delete_argocd)
      assert_includes scenario.events, :doks_diagnostics
      assert_includes scenario.events, :delete_monitoring
      assert_includes scenario.events, :wait_for_volume
    end
  end

  def test_checks_cluster_access_before_bootstrap_and_leaves_tunnel_up_during_cleanup
    with_scenario(use_bastion: true) do |scenario|
      capture_io { scenario.run }

      names = scenario.events
      assert_operator names.index(:tunnel), :<, names.index(:api_probe)
      assert_operator names.index(:api_probe), :<, names.index(:bootstrap)
      assert_operator names.index(:wait_for_volume), :<, names.index(:close_tunnel)
    end
  end

  def test_reports_doks_status_if_kubeconfig_is_unavailable
    with_scenario(fail_kubeconfig: true) do |scenario|
      error = assert_raises(RuntimeError) { capture_io { scenario.run } }

      assert_equal "missing kubeconfig", error.message
      assert_equal [:doks_diagnostics, :capture_resources], scenario.events
    end
  end

  private

  def git(*args)
    stdout, stderr, status = Open3.capture3("git", *args)
    assert status.success?, stderr
    stdout
  end

  class FakeRepository
    attr_reader :revision

    def initialize(events)
      @events = events
      @revision = "a" * 40
    end

    def ssh_url = "ssh://git@github.com/example/platform.git"
    def branch = "opsd-ci/test"

    def publish(layers:, **)
      raise "missing hello-web fixture" unless layers.join("40-applications/hello-web.yaml").read.include?("Hello from OPSd v1")

      @events << :publish
    end

    def replace_file(path, contents)
      raise "wrong GitOps update" unless path == "environments/integration/layers/40-applications/hello-web.yaml" &&
                                        contents.include?("Hello from OPSd v2")

      @revision = "b" * 40
      @events << :update_git
    end
  end

  def with_scenario(fail_probe: false, fail_kubeconfig: false, use_bastion: false)
    Dir.mktmpdir("opsd-gitops-test-") do |directory|
      root = Pathname(directory)
      bootstrap = root.join("layers/00-bootstrap/argocd")
      bootstrap.join("applications").mkpath
      root.join("layers/40-applications").mkpath
      bootstrap.join("applications/applications.yaml").write("kind: Application\nmetadata: { name: opsd-applications }\n")
      bootstrap.join("root-application.yaml").write("kind: Application\nmetadata: { name: opsd-root }\n")
      bootstrap.join("test-layer.yaml").write("kind: Application\nmetadata: { name: custom-observability }\n")
      events = []
      repository = FakeRepository.new(events)
      bastion = FakeBastion.new(events) if use_bastion
      manifest = root.join("manifest.yaml")
      manifest.write(<<~YAML)
        spec:
          compute_groups:
            - delivery:
                source:
                  github:
                    repository_url: #{repository.ssh_url}
                    revision: #{repository.branch}
                    environment_path: environments/integration
          layers:
            monitoring:
              components:
                kube-prometheus-stack:
                  values:
                    grafana:
                      admin:
                        existingSecret: ci-grafana-operator
      YAML
      yield FakeScenario.new(
        rendered: root, manifest_path: manifest, iac_tool: "tofu",
        environment: { "PATH" => ENV.fetch("PATH") }, opsd: "opsd", repository:,
        read_key: "test-read-key", fail_probe:, fail_kubeconfig:, events:, bastion:,
        before_cleanup: -> { events << :capture_resources }
      )
    end
  end

  class FakeBastion
    def initialize(events)
      @events = events
    end

    def connect(ip:, user:, kubeconfig:, context:, guide:)
      raise "wrong bastion inputs" unless ip == "198.51.100.1" && user == "bastion" && context == "test-cluster"
      raise "missing kubeconfig or guide path" unless File.file?(kubeconfig) && guide.basename.to_s == "bastion-access.md"

      @events << :tunnel
    end

    def close
      @events << :close_tunnel
    end
  end

  class FakeScenario < OPSd::GitOpsMonitoringScenario
    attr_reader :events

    def initialize(fail_probe:, fail_kubeconfig:, events:, **options)
      super(**options)
      @fail_probe = fail_probe
      @fail_kubeconfig = fail_kubeconfig
      @events = events
    end

    private

    def install_kubectl(_directory)
      # The lifecycle test supplies a fake cluster interface.
    end

    def verify_persistence(password)
      raise "missing generated password" if password.empty?

      @events << :verify
      raise "persistence failed" if @fail_probe
    end

    def report_doks_status
      @events << :doks_diagnostics
    end

    def run!(environment, *args, **)
      case args
      when ["tofu", "output", "-raw", "kubeconfig_raw"]
        raise "missing kubeconfig" if @fail_kubeconfig

        "temporary test config"
      when ["kubectl", "config", "current-context"]
        raise "test kubeconfig is not private" unless File.stat(environment.fetch("KUBECONFIG")).mode & 0o777 == 0o600

        "test-cluster"
      when ["tofu", "output", "-raw", "bastion_ip_address"]
        "198.51.100.1"
      when ["tofu", "output", "-raw", "bastion_user"]
        "bastion"
      when ["kubectl", "--context", "test-cluster", "get", "namespace", "kube-system", "--request-timeout=30s"]
        @events << :api_probe
        ""
      when ["opsd", "bootstrap", "--context", "test-cluster", "--manifest", @manifest_path]
        raise "missing read key" unless environment["OPSD_ARGOCD_REPO_SSH_PRIVATE_KEY"] == "test-read-key"
        @events << :bootstrap
        ""
      else
        raise "Unexpected command #{args.inspect}"
      end
    end

    def kubectl(*args, input: nil)
      case args
      in ["-n", "argocd", "get", "applications.argoproj.io", "-o", "json", "--request-timeout=10s"]
        @events << :wait
        return JSON.generate("items" => %w[opsd-root custom-observability opsd-applications].map do |name|
          { "metadata" => { "name" => name }, "status" => {
            "health" => { "status" => "Healthy" }, "sync" => { "status" => "Synced", "revision" => @repository.revision }
          } }
        end)
      in ["-n", "default", "rollout", "status", "deployment/hello-web", "--timeout=180s"]
        @events << :rollout
      in ["get", "--raw", "/api/v1/namespaces/default/services/hello-web:http/proxy/", "--request-timeout=15s"]
        updated = @repository.revision.start_with?("b")
        @events << (updated ? :hello_v2 : :hello_v1)
        return updated ? "Hello from OPSd v2\n" : "Hello from OPSd v1\n"
      in ["get", "nodes", "--request-timeout=10s"]
        @events << :diagnostics
      in [*, "--request-timeout=10s"]
        raise "diagnostic command unavailable"
      in ["create", "-f", "-"]
        raise "missing operator Secret" unless JSON.parse(input).fetch("items").any? { |item| item["kind"] == "Secret" }
      in ["apply", "-f", String, "-f", String]
        @events << :seed
      in ["delete", "namespace", "argocd", *]
        @events << :delete_argocd
      in ["-n", "monitoring", "get", "pvc", *]
        return JSON.generate("items" => [{ "spec" => { "volumeName" => "test-volume" } }])
      in ["delete", "namespace", "monitoring", *]
        @events << :delete_monitoring
      in ["wait", "--for=delete", "--timeout=180s", "pv/test-volume"]
        @events << :wait_for_volume
      else
        raise "Unexpected kubectl call #{args.inspect}"
      end
      ""
    end
  end
end
