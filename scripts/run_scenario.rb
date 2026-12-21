#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "pathname"
require "rbconfig"
require "shellwords"
require "tempfile"
require "tmpdir"
require "yaml"

require_relative "../ci/public_scenario_matrix"
require_relative "../ci/bastion_access"
require_relative "../ci/command_runner"
require_relative "../ci/digitalocean_database_visibility"
require_relative "../ci/digitalocean_kubernetes_upgrade"
require_relative "../ci/digitalocean_network_allocator"
require_relative "../ci/digitalocean_release_smoke"
require_relative "../ci/digitalocean_teardown_audit"
require_relative "../ci/digitalocean_version_resolver"
require_relative "../ci/doks_region"
require_relative "../ci/gitops_monitoring_scenario"
require_relative "../ci/lifecycle_apply"
require_relative "../ci/lifecycle_plan"
require_relative "../ci/lifecycle_report"
require_relative "../ci/lifecycle_stages"
require_relative "../ci/network_lease"
require_relative "../ci/private_gitops_repository"
require_relative "../ci/resource_name"
require_relative "../ci/version_target"

TEST_ROOT = Pathname(__dir__).join("..").realpath
CLI_ROOT = Pathname(ENV.fetch("OPSD_CLI_ROOT")).realpath
scenario_id = ENV.fetch("OPSD_PUBLIC_SCENARIO")
modules_ref = ENV.fetch("OPSD_PUBLIC_MODULES_REF")
iac_tool = ENV.fetch("OPSD_PUBLIC_IAC_TOOL")
execution_mode = ENV.fetch("OPSD_EXECUTION_MODE", "plan")
compatibility_file = Pathname(ENV.fetch("OPSD_PUBLIC_COMPATIBILITY_FILE", "ci/public-compatibility.yaml"))
compatibility_file = TEST_ROOT.join(compatibility_file) unless compatibility_file.absolute?

abort "Unsupported IaC tool: #{iac_tool}" unless %w[terraform tofu render-only].include?(iac_tool)
abort "Unsupported execution mode: #{execution_mode}" unless %w[plan apply].include?(execution_mode)
abort "render-only scenarios cannot run in apply mode" if iac_tool == "render-only" && execution_mode == "apply"

report = OPSd::LifecycleReport.new
if execution_mode == "apply"
  report.versions(iac_tool, cli_root: CLI_ROOT, test_root: TEST_ROOT, modules_ref: modules_ref)
  # Exit handlers run in reverse order. Report after recovery, even on an early setup error.
  at_exit do
    report.finish(failed: !$!.nil?)
    report.publish(iac_tool)
  end
end

config = YAML.load_file(compatibility_file)
scenario = OPSd::PublicScenarioMatrix.expand(config).find { |entry| entry.fetch("id") == scenario_id }
abort "Unknown public scenario: #{scenario_id}" if scenario.nil?
abort "Scenario #{scenario_id} does not support #{execution_mode}" unless scenario.fetch("execution_modes").include?(execution_mode)

if scenario.fetch("monitoring_persistence")
  read_key = ENV.delete("OPSD_ARGOCD_REPO_SSH_PRIVATE_KEY")
  abort "Missing read-only Argo CD deploy key" if read_key.to_s.strip.empty?
  token = ENV.delete("OPSD_PLATFORM_DNS_TOKEN")
  tls_hostname = ENV.fetch("OPSD_PLATFORM_TLS_HOSTNAME", "").strip
  tls_email = ENV.fetch("OPSD_PLATFORM_ACME_EMAIL", "").strip
  unless tls_hostname.empty? && tls_email.empty?
    abort "Gateway TLS requires both OPSD_PLATFORM_TLS_HOSTNAME and OPSD_PLATFORM_ACME_EMAIL" if tls_hostname.empty? || tls_email.empty?
    gateway = scenario.fetch("manifest_overrides").dig("components", "infrastructure", "gateway-api", "values")
    abort "Gateway TLS requires the private Gateway profile" unless gateway&.dig("private", "enabled") == true

    acme = { "server" => "staging", "email" => tls_email }
    gateway.fetch("private")["hostname"] = tls_hostname
    gateway["acme"] = acme
    scenario["expected_gateway_tls"] = { "hostnames" => { "private" => tls_hostname }, "acme" => acme }
  end
  if scenario.fetch("expected_gateway_tls").any?
    dns_token = token
    abort "Gateway TLS requires a DigitalOcean DNS token in OPSD_PLATFORM_DNS_TOKEN" if dns_token.to_s.strip.empty?
  end

  gitops_repository = OPSd::PrivateGitOpsRepository.new(
    repository: ENV.fetch("OPSD_GITOPS_REPOSITORY", ""),
    token: ENV.delete("OPSD_GITOPS_PUBLISHER_TOKEN"),
    run_id: "#{ENV.fetch('GITHUB_RUN_ID', Process.pid.to_s)}-#{ENV.fetch('GITHUB_RUN_ATTEMPT', '1')}"
  )
  gitops_repository.verify_private!
  overrides = scenario.fetch("manifest_overrides").fetch("gitops_repository")
  overrides.merge!("repository_url" => gitops_repository.ssh_url, "revision" => gitops_repository.branch)
  bastion_config = scenario.dig("manifest_overrides", "components", "infrastructure", "bastion")
  if bastion_config&.fetch("enabled")
    bastion = OPSd::BastionAccess.new(cidr: ENV.fetch("OPSD_BASTION_SSH_CIDR", ""))
    at_exit { bastion.close }
    bastion_config.fetch("values").merge!(bastion.manifest_values)
  end
end

job_id = OPSd::ResourceName.job_id(
  scenario: scenario_id, engine: iac_tool, cli_ref: ENV.fetch("OPSD_CLI_REF", "current"), modules_ref:
)
run_root = Pathname(Dir.mktmpdir("opsd-#{iac_tool}-#{job_id}-"))
workspace_root = run_root.join("workspace")
manifest_path = run_root.join("environment.yaml")
opsd = CLI_ROOT.join("bin/opsd").to_s

child_env = {
  "PATH" => ENV.fetch("PATH", ""),
  "OPSD_APP_ROOT" => CLI_ROOT.to_s,
  "OPSD_WORKSPACE_ROOT" => workspace_root.to_s,
  "OPSD_PROFILE" => "ci",
  "OPSD_MODULES_DIGITALOCEAN_REF" => modules_ref
}
if scenario["kubernetes_modules_ref"]
  child_env["OPSD_MODULES_KUBERNETES_REF"] = ENV.fetch("OPSD_PUBLIC_KUBERNETES_MODULES_REF", scenario.fetch("kubernetes_modules_ref"))
end

def command_text(command)
  Shellwords.join(command)
end

COMMAND_RUNNER = OPSd::CommandRunner.new
RENDERED_MODULE_NAMES = {
  "managed-mysql" => "mysql",
  "managed-postgres" => "postgres",
  "managed-valkey" => "valkey"
}.freeze

def run!(environment, command, chdir: CLI_ROOT, retries: 1, retry_delay: 0, retry_on: nil)
  puts "$ #{command_text(command)}"
  COMMAND_RUNNER.run!(environment, command, chdir: chdir, retries: retries, retry_delay: retry_delay, retry_on: retry_on)
rescue RuntimeError => e
  abort e.message
end

def run_with_input!(environment, command, input, chdir: CLI_ROOT)
  puts "$ #{command_text(command)} < stdin"
  stdout, stderr, status = Open3.capture3(environment, *command, stdin_data: input, chdir: chdir.to_s)
  print stdout unless stdout.empty?
  warn stderr unless stderr.empty?
  return if status.success?

  abort "Command failed with status #{status.exitstatus || 1}: #{command_text(command)}"
end

def opsd_command(opsd, *arguments)
  [opsd, *arguments]
end

def assert_rendered_components!(manifest_path, rendered, required_modules:, base_modules:)
  manifest = YAML.load_file(manifest_path)
  spec = manifest.fetch("spec", {})
  module_source = rendered.join("main.tf").read
  required_modules.uniq.each do |required_module|
    module_name = RENDERED_MODULE_NAMES.fetch(required_module, required_module)
    next if module_source.match?(/module\s+"#{Regexp.escape(module_name)}"\s*\{/)

    # A module is required for the lifecycle only after its corresponding step
    # has been applied. Earlier stages intentionally do not contain it.
    next unless Array(spec["databases"]).any? { |entry| entry.is_a?(Hash) && entry.fetch("engine", "") == required_module.delete_prefix("managed-") } ||
                Array(spec["caches"]).any? { |entry| entry.is_a?(Hash) && entry.fetch("engine", "") == required_module.delete_prefix("managed-") } ||
                base_modules.include?(required_module)

    abort "Rendered configuration is missing required module [#{required_module}] for #{manifest_path}"
  end

  if Array(spec["caches"]).empty? && module_source.match?(/module\s+"valkey"\s*\{/)
    abort "Rendered configuration still contains Valkey after it was removed"
  end
end

def remove_placeholder_credentials!(rendered)
  rendered.glob("**/*.tfvars").each do |tfvars_file|
    content = tfvars_file.read
    sanitized = content.lines.reject { |line| line.include?("set-via-TF_VAR_digitalocean_token") }.join
    tfvars_file.write(sanitized) unless sanitized == content
  end
end

def namespace_manifest!(manifest_path, iac_tool, job_id)
  manifest = YAML.load_file(manifest_path)
  metadata = manifest.fetch("metadata")
  metadata["name"] = OPSd::ResourceName.bounded(metadata.fetch("name"), [iac_tool, job_id])
  File.write(manifest_path, YAML.dump(manifest))
end

def apply_manifest_overrides!(manifest_path, overrides)
  return if overrides.empty?

  manifest = YAML.load_file(manifest_path)
  spec = manifest.fetch("spec")
  if overrides["gitops_repository"]
    repository = overrides.fetch("gitops_repository")
    compute = spec.fetch("compute_groups").first
    delivery = compute.fetch("delivery")
    delivery["mode"] = "gitops"
    delivery["source"] = {
      "mode" => "github",
      "github" => {
        "repository_url" => repository.fetch("repository_url"),
        "revision" => repository.fetch("revision"),
        "environment_path" => repository.fetch("environment_path")
      }
    }
  end
  overrides.fetch("kubernetes_config", {}).each do |key, value|
    spec.fetch("compute_groups").first.fetch("config")[key] = value
  end
  overrides.fetch("components", {}).each do |layer, components|
    target = spec.fetch("layers").fetch(layer).fetch("components")
    components.each do |component, settings|
      target[component] ||= {}
      target[component].merge!(settings)
    end
  end
  if overrides.key?("layers")
    spec["layers"] = OPSd::PublicScenarioMatrix.deep_merge(spec.fetch("layers"), overrides.fetch("layers"))
  end
  File.write(manifest_path, YAML.dump(manifest))
end

def assert_removed_components!(rendered, removed_modules:)
  module_source = rendered.join("main.tf").read
  removed_modules.each do |removed_module|
    module_name = RENDERED_MODULE_NAMES.fetch(removed_module, removed_module)
    next unless module_source.match?(/module\s+"#{Regexp.escape(module_name)}(?:_\d+)?"\s*\{/)

    abort "Rendered configuration still contains removed module [#{removed_module}]"
  end
end

def assert_gateway_profiles!(manifest_path, rendered, expected_profiles:)
  manifest = YAML.load_file(manifest_path)
  component = manifest.dig("spec", "layers", "infrastructure", "components", "gateway-api") || {}
  values = component.fetch("values", {})
  enabled_profiles = %w[public private].select { |profile| values.dig(profile, "enabled") == true }
  unless enabled_profiles.sort == expected_profiles.sort
    abort "Manifest Gateway profiles #{enabled_profiles.inspect} do not match scenario expectation #{expected_profiles.inspect}"
  end

  gateway_dir = rendered.join("layers", "10-infrastructure", "gateways")
  rendered_profiles = gateway_dir.directory? ? gateway_dir.glob("*.yaml").map { |path| path.basename(".yaml").to_s }.sort : []
  unless rendered_profiles == expected_profiles.sort
    abort "Rendered Gateway profiles #{rendered_profiles.inspect} do not match scenario expectation #{expected_profiles.inspect}"
  end

  expected_profiles.each do |profile|
    gateway = YAML.load_file(gateway_dir.join("#{profile}.yaml"))
    abort "#{profile} profile did not render a Gateway" unless gateway["kind"] == "Gateway"
    abort "#{profile} Gateway does not use the DOKS-managed Cilium class" unless gateway.dig("spec", "gatewayClassName") == "cilium"
    next unless profile == "private"

    network = gateway.dig("spec", "infrastructure", "annotations", "service.beta.kubernetes.io/do-loadbalancer-network")
    abort "Private Gateway is missing the internal load balancer setting" unless network == "INTERNAL"
  end
end

def assert_gateway_tls!(rendered, expected_tls:)
  return if expected_tls.empty?

  certificates_dir = rendered.join("layers", "10-infrastructure", "gateways", "certificates")
  cert_manager = YAML.load_file(certificates_dir.join("cert-manager.yaml"))
  abort "cert-manager Application did not render" unless cert_manager["kind"] == "Application"
  abort "cert-manager chart is not pinned" if cert_manager.dig("spec", "source", "targetRevision").to_s.empty?

  issuer = YAML.load_file(certificates_dir.join("cluster-issuer.yaml"))
  abort "ClusterIssuer did not render" unless issuer["kind"] == "ClusterIssuer"
  expected_server = expected_tls.dig("acme", "server") == "staging" ?
    "https://acme-staging-v02.api.letsencrypt.org/directory" :
    "https://acme-v02.api.letsencrypt.org/directory"
  abort "ClusterIssuer did not use the expected ACME server" unless issuer.dig("spec", "acme", "server") == expected_server
  solver = issuer.dig("spec", "acme", "solvers", 0, "dns01", "digitalocean")
  abort "ClusterIssuer is missing the DigitalOcean DNS-01 solver" unless solver.is_a?(Hash)

  expected_tls.fetch("hostnames").each do |profile, hostname|
    gateway = YAML.load_file(rendered.join("layers", "10-infrastructure", "gateways", "#{profile}.yaml"))
    listener = gateway.dig("spec", "listeners").find { |entry| entry["name"] == "https" }
    abort "#{profile} Gateway HTTPS listener has the wrong hostname" unless listener&.fetch("hostname") == hostname
    abort "#{profile} Gateway listener does not terminate TLS" unless listener&.dig("tls", "mode") == "Terminate"

    certificate = YAML.load_file(certificates_dir.join("#{profile}.yaml"))
    abort "#{profile} Certificate does not cover its Gateway hostname" unless certificate.dig("spec", "dnsNames") == [hostname]
    secret_name = certificate.dig("spec", "secretName")
    reference = listener.dig("tls", "certificateRefs", 0)
    abort "#{profile} Gateway does not reference the issued TLS Secret" unless reference&.fetch("name") == secret_name
  end
end

def assert_external_dns!(rendered, expected:)
  return if expected.empty?

  application_path = rendered.join("layers", "10-infrastructure", "external-dns.yaml")
  abort "ExternalDNS Application did not render" unless application_path.file?
  application = YAML.load_file(application_path)
  abort "ExternalDNS chart is not pinned" unless application.dig("spec", "source", "targetRevision") == "1.23.0"
  values = YAML.safe_load(application.dig("spec", "source", "helm", "values"))
  abort "ExternalDNS is missing Gateway API route and Service sources" unless values.fetch("sources").sort == %w[gateway-httproute service]
  abort "ExternalDNS is missing the configured domain filters" unless values.fetch("domainFilters") == expected.fetch("domain_filters")
  abort "ExternalDNS TXT ownership policy is incorrect" unless values.fetch("registry") == "txt" && values.fetch("txtOwnerId") == expected.fetch("txt_owner_id")
  abort "ExternalDNS deletion policy is unsafe or unexpected" unless values.fetch("policy") == expected.fetch("policy", "upsert-only")
  webhook_env = values.dig("provider", "webhook", "env")
  token = webhook_env.find { |entry| entry["name"] == "DO_TOKEN" }
  secret_ref = token&.dig("valueFrom", "secretKeyRef")
  abort "ExternalDNS token is not sourced from a Kubernetes Secret" unless secret_ref == {
    "name" => expected.fetch("token_secret_name", "digitalocean-dns"),
    "key" => "access-token"
  }
  abort "ExternalDNS domain filter is not applied to the webhook" unless webhook_env.any? do |entry|
    entry["name"] == "DO_DOMAIN_FILTER" && entry["value"] == expected.fetch("domain_filters").join(",")
  end
  abort "ExternalDNS webhook provider is not configured" unless values.dig("provider", "name") == "webhook" &&
    values.dig("extraArgs", "webhook-provider-url") == "http://localhost:8080"
end

def assert_external_secrets!(rendered, expected:)
  return unless expected

  application_path = rendered.join("layers", "10-infrastructure", "external-secrets.yaml")
  abort "External Secrets Operator Application did not render" unless application_path.file?
  application = YAML.load_file(application_path)
  abort "External Secrets Operator chart source is incorrect" unless application.dig("spec", "source", "repoURL") == "https://charts.external-secrets.io" &&
    application.dig("spec", "source", "chart") == "external-secrets"
  abort "External Secrets Operator chart is not pinned" unless application.dig("spec", "source", "targetRevision") == "2.12.0"
  abort "External Secrets Operator namespace is incorrect" unless application.dig("spec", "destination", "namespace") == "external-secrets"
  values = YAML.safe_load(application.dig("spec", "source", "helm", "values"))
  abort "External Secrets Operator CRDs are not enabled" unless values.fetch("installCRDs") == true
  abort "External Secrets Operator namespace is not created by Argo CD" unless application.dig("spec", "syncPolicy", "syncOptions").include?("CreateNamespace=true")
  project_path = rendered.join("layers", "00-bootstrap", "argocd", "projects", "infrastructure.yaml")
  if project_path.file?
    project = YAML.load_file(project_path)
    abort "External Secrets chart repository is not allowed by the infrastructure project" unless project.dig("spec", "sourceRepos").include?("https://charts.external-secrets.io")
  end
  abort "Rendered operator manifest unexpectedly contains bootstrap credentials" if File.read(application_path).match?(/accessToken|DIGITALOCEAN_ACCESS_TOKEN/)
end

def assert_platform_validation!(rendered, module_ids: %w[external-dns argocd])
  lock = YAML.load_file(rendered.join("opsd.lock.yaml"))
  module_ids.each do |module_id|
    chart_output = rendered.join("platform", "helm", "#{module_id}.yaml")
    abort "Platform render did not include the #{module_id} Helm output" unless chart_output.file?
    abort "Platform Helm output is empty for #{module_id}" if chart_output.read.strip.empty?
    chart_pin = Array(lock["helm_charts"]).find { |chart| chart["module"] == module_id }
    abort "opsd.lock.yaml is missing the #{module_id} chart digest" unless chart_pin && chart_pin["digest"].to_s.match?(/\Asha256:[0-9a-f]{64}\z/)
  end

  root_application = rendered.join("layers", "00-bootstrap", "argocd", "root-application.yaml")
  abort "Platform render did not include the Argo CD root Application" unless root_application.file?

  abort "opsd.lock.yaml is missing the pinned Kubernetes module commit" unless lock.dig("kubernetes_modules", "commit").to_s.match?(/\A[0-9a-f]{40}\z/)
end

def configure_local_backend!(rendered, state_path)
  rendered.join("backend.tf").write(<<~HCL)
    terraform {
      backend "local" {
        path = #{state_path.to_s.dump}
      }
    }
  HCL
end

def destroy_with_retries!(environment, iac_tool, chdir:, retries: 12, retry_delay: 15)
  command = [iac_tool, "destroy", "-auto-approve", "-input=false", "-lock=false"]
  puts "$ #{command_text(command)}"
  COMMAND_RUNNER.run!(
    environment,
    command,
    chdir: chdir,
    retries: retries,
    retry_delay: retry_delay,
    retry_on: OPSd::CommandRunner::TRANSIENT_API_ERROR
  )
end

region = OPSd::DoksRegion.profile_region(execution_mode, scenario)
run_with_input!(child_env, opsd_command(opsd, "config", "profile", "create", "ci"), "digitalocean\n\n#{region}\n")
run!(child_env, opsd_command(opsd, "config", "profile", "use", "ci"))
run!(child_env, opsd_command(opsd, "init", "blueprint", scenario.fetch("blueprint"), manifest_path.to_s, "--variant", scenario.fetch("variant")))
namespace_manifest!(manifest_path, iac_tool, job_id)
apply_manifest_overrides!(manifest_path, scenario.fetch("manifest_overrides", {}))
active_rendered = nil
if execution_mode == "apply"
  manifest = YAML.load_file(manifest_path)
  if (size = scenario.dig("metadata", "doks_node_size")) && !ENV["OPSD_DOKS_REGION"].to_s.empty?
    OPSd::DoksRegion.verify!(manifest, region, size)
  end
  config = manifest.dig("spec", "compute_groups", 0, "config")
  native = config && config["cluster_subnet"] && config["service_subnet"]
  lease_directory = ENV.fetch("OPSD_DOKS_LEASE_DIR", "")
  if ENV["OPSD_DOKS_PARALLEL"] == "true"
    abort "Parallel apply requires a dedicated VPC and native subnets" unless native && config["create_vpc"] != false
    abort "Parallel apply requires a shared network lease directory" if lease_directory.empty?
    parallel_engine = iac_tool
  end
  if native
    unless lease_directory.empty?
      lease = OPSd::NetworkLease.new(directory: lease_directory, owner: job_id)
      # No cloud writes before active_rendered is set. Once apply starts,
      # only a successful teardown audit can return the lease.
      at_exit { lease.release! unless active_rendered }
    end
    token = ENV["DIGITALOCEAN_TOKEN"] || ENV["TF_VAR_digitalocean_token"]
    allocator = OPSd::DigitalOceanNetworkAllocator.new(token:, lease:, parallel_engine:)
    config.merge!(allocator.allocate(config))
    File.write(manifest_path, YAML.dump(manifest))
    puts "Allocated non-overlapping VPC-native test networks."
  end
end
if scenario.fetch("platform_validation", false)
  run!(child_env, opsd_command(opsd, "modules", "sync", manifest_path.to_s))
end

upgrade_metadata = scenario.dig("metadata", "version_upgrade") || {}
version_resolution = nil
if execution_mode == "apply" && upgrade_metadata.any?
  manifest = YAML.load_file(manifest_path)
  engines = Array(upgrade_metadata["databases"])
  resolver = OPSd::DigitalOceanVersionResolver.new(
    token: ENV.fetch("DIGITALOCEAN_TOKEN") { ENV.fetch("TF_VAR_digitalocean_token") }
  )
  version_resolution = resolver.resolve(region: manifest.dig("metadata", "region"), engines: engines)
  File.write(run_root.join("version-resolution.yaml"), YAML.dump(version_resolution))
  kubernetes_versions = version_resolution.fetch("kubernetes")
  kubernetes_summary = kubernetes_versions["previous"] ?
    "#{kubernetes_versions["previous"]} -> #{kubernetes_versions["latest"]}" : kubernetes_versions["latest"]
  puts "Resolved provider versions: Kubernetes #{kubernetes_summary}" \
       + (engines.empty? ? "" : ", databases #{engines.join(", ")}")
end

stages = OPSd::LifecycleStages.build(scenario, version_resolution, execution_mode:)

cleanup_done = false
state_path = run_root.join("#{iac_tool}.tfstate")
if execution_mode == "apply"
  token = ENV["DIGITALOCEAN_TOKEN"] || ENV["TF_VAR_digitalocean_token"]
  abort "A DigitalOcean token is required for teardown verification" if token.to_s.empty?

  teardown_audit = OPSd::DigitalOceanTeardownAudit.new(token:)
  database_visibility = OPSd::DigitalOceanDatabaseVisibility.new(token:)
  release_smoke = OPSd::DigitalOceanReleaseSmoke.new(token:) if scenario.dig("metadata", "release_smoke")
end
at_exit do
  failure = $!
  report.finish(failed: !failure.nil?)
  begin
    if execution_mode == "apply" && !cleanup_done && active_rendered&.directory?
      warn "Cleaning up the active integration environment"
      teardown_audit.capture(state_path)
      begin
        report.record(:recovery_destroy) { destroy_with_retries!(child_env, iac_tool, chdir: active_rendered) }
      ensure
        report.record(:audit) { teardown_audit.verify! }
      end
      lease&.release!
    end
  rescue StandardError => error
    warn "Integration cleanup verification failed: #{error.message}"
    exit 1 unless failure
  ensure
    begin
      gitops_repository&.remove_branch
    rescue StandardError => error
      warn "GitOps branch cleanup failed: #{error.message}"
      report.phase = :branch_cleanup
      exit 1 unless failure
    end
  end
end

doks_upgrade = nil
upgrade_replanned = false
stages.each_with_index do |stage, index|
  report.stage = index + 1
  report.phase = :prepare
  operation = stage["operation"]
  unless operation.nil?
    command, args = operation
    if command.length == 3 && command[0] == "add"
      resource = command[1]
      value = command[2]
      run!(child_env, opsd_command(opsd, "add", resource, value, manifest_path.to_s, *args))
    elsif command.length == 2 && command[0] == "remove"
      resource = command[1]
      resource_id = args.fetch(0) { abort "Missing resource id for remove #{resource}" }
      run!(child_env, opsd_command(opsd, "remove", resource, manifest_path.to_s, resource_id, *args.drop(1)))
    else
      abort "Unsupported public scenario operation: #{command.inspect}"
    end
  end

  upgrade_check = nil
  if stage["label"] == "upgrade-kubernetes" && stage["kubernetes_target"] == "latest"
    versions = version_resolution.fetch("kubernetes")
    upgrade_check = OPSd::DigitalOceanKubernetesUpgrade.new(token:, state_path:, catalog_target: versions.fetch("latest"))
    versions["latest"] = upgrade_check.select!
    File.write(run_root.join("version-resolution.yaml"), YAML.dump(version_resolution))
  end
  release_smoke.update_manifest!(manifest_path) if stage["in_place_update"]
  OPSd::VersionTarget.apply!(
    manifest_path, version_resolution, kubernetes: stage["kubernetes_target"], database: stage["database_target"]
  )

  rendered = run_root.join("rendered-#{index}")
  rendered = run_root.join("rendered-#{index}-replan") if upgrade_check && upgrade_replanned
  run!(child_env, opsd_command(opsd, "validate", "manifest", manifest_path.to_s))
  if scenario.fetch("platform_validation", false)
    run!(child_env, opsd_command(opsd, "validate", "manifest", manifest_path.to_s, "--platform"))
    run!(child_env, opsd_command(opsd, "validate", "manifest", manifest_path.to_s, "--platform", "--offline"))
  end
  render_args = ["render", "manifest", manifest_path.to_s, "--output", rendered.to_s]
  render_args << "--include-platform" if scenario.fetch("platform_validation", false)
  run!(child_env, opsd_command(opsd, *render_args))
  remove_placeholder_credentials!(rendered) if execution_mode == "apply"
  assert_rendered_components!(
    manifest_path,
    rendered,
    required_modules: scenario.fetch("required_modules", []),
    base_modules: scenario.fetch("base_modules", [])
  )
  assert_gateway_profiles!(manifest_path, rendered, expected_profiles: scenario.fetch("expected_gateway_profiles", []))
  assert_gateway_tls!(rendered, expected_tls: scenario.fetch("expected_gateway_tls", {}))
  assert_external_dns!(rendered, expected: scenario.fetch("expected_external_dns", {}))
  assert_external_secrets!(rendered, expected: scenario.fetch("expected_external_secrets", false))
  if scenario.fetch("monitoring_persistence")
    modules = %w[argocd kube-prometheus-stack loki alloy]
    modules << "external-secrets" if scenario.fetch("expected_external_secrets")
    modules << "cert-manager" if scenario.fetch("expected_gateway_tls").any?
    assert_platform_validation!(rendered, module_ids: modules)
  elsif scenario.fetch("platform_validation", false)
    assert_platform_validation!(rendered)
  end
  removing = operation&.first&.first == "remove"
  removed_modules = removing ? stage.fetch("covers", []) : []
  assert_removed_components!(rendered, removed_modules:) if removing
  if iac_tool == "render-only"
    puts "Completed render-only scenario stage: #{stage.fetch('label')}"
    next
  end
  report.phase = :initialize
  configure_local_backend!(rendered, state_path)
  run!(child_env, [iac_tool, "init", "-input=false"], chdir: rendered, retries: 3, retry_delay: 5)
  # The rendered directory is a generated artifact. Normalize it first, then
  # keep the check below as a guard against non-deterministic formatting.
  run!(child_env, [iac_tool, "fmt", "-recursive"], chdir: rendered)
  run!(child_env, [iac_tool, "fmt", "-check", "-recursive"], chdir: rendered)
  run!(child_env, [iac_tool, "validate"], chdir: rendered)
  if execution_mode == "plan"
    run!(
      child_env,
      [iac_tool, "plan", "-refresh=false", "-input=false", "-lock=false", "-var=digitalocean_token=public-plan-placeholder"],
      chdir: rendered
    )
  else
    saved_plan = run_root.join("lifecycle.plan")
    begin
      plan = OPSd::LifecycleApply.run!(
        child_env, iac_tool, chdir: rendered, saved_plan:, state_path:, teardown_audit:, runner: COMMAND_RUNNER,
        retry_overlay: index.zero? && !parallel_engine.nil? && scenario_id == "digitalocean-kubernetes-lifecycle"
      ) do
        report.phase = :plan
        plan = OPSd::LifecyclePlan.prepare!(
          saved_plan, database_visibility:, state_path:, doks_upgrade:,
          removed_modules: removed_modules.map { |name| RENDERED_MODULE_NAMES.fetch(name, name) }
        ) do
          run!(child_env, [iac_tool, "plan", "-refresh=true", "-input=false", "-lock=false", "-out=#{saved_plan}"], chdir: rendered)
          plan_json, _, status = Open3.capture3(child_env, iac_tool, "show", "-json", saved_plan.to_s, chdir: rendered.to_s)
          abort "Unable to inspect the saved lifecycle plan" unless status.success?

          JSON.parse(plan_json)
        end
        release_smoke.verify_plan!(plan) if stage["in_place_update"]
        upgrade_check&.verify_plan!(plan)

        # Use this initialized stage for cleanup even if the saved plan applies only partially.
        report.phase = :apply
        active_rendered = rendered
        plan
      end
      report.phase = :verify
      teardown_audit.capture(state_path)
      if upgrade_check
        doks_upgrade = OPSd::LifecyclePlan::DoksUpgrade.from_plan(plan)
      end
      database_visibility.verify_created!(plan, state_path)
      release_smoke&.verify_cluster!(state_path, auto_upgrade: stage["in_place_update"] == true)
    rescue OPSd::DigitalOceanKubernetesUpgrade::Changed
      # Only the read-only check immediately before apply can request a replan.
      raise "DOKS upgrade path did not stabilize after replanning" if upgrade_replanned

      warn "DOKS upgrade path changed. Discarding the saved plan and rendering a fresh configuration."
      upgrade_replanned = true
      redo
    rescue OPSd::CommandRunner::Failure => error
      abort error.message
    rescue JSON::ParserError
      abort "Unable to parse the saved lifecycle plan"
    ensure
      FileUtils.rm_f(saved_plan)
    end
  end
  puts "Completed public scenario stage: #{stage.fetch('label')}"
end

if execution_mode == "apply"
  report.phase = :platform
  final_rendered = run_root.join("rendered-#{stages.length - 1}")
  if scenario.fetch("monitoring_persistence")
    OPSd::GitOpsMonitoringScenario.new(
      rendered: final_rendered, manifest_path:, iac_tool:, environment: child_env, opsd:,
      repository: gitops_repository, read_key:, bastion:, dns_token:,
      before_cleanup: -> { teardown_audit.capture(state_path) }
    ).run
  end
  report.record(:destroy) { destroy_with_retries!(child_env, iac_tool, chdir: final_rendered) }
  cleanup_done = true
  report.record(:audit) { teardown_audit.verify! }
  lease&.release!
  report.phase = :branch_cleanup
  gitops_repository&.remove_branch
end

puts "Scenario passed: #{scenario_id} (#{iac_tool}, modules #{modules_ref}, mode #{execution_mode})"
