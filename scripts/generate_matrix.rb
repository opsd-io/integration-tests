#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "yaml"

require_relative "../ci/public_scenario_matrix"

def immutable_ref(repository, ref)
  return ref if repository.to_s.empty? || ref.match?(/\A[0-9a-f]{40}\z/i)

  candidates = ["refs/heads/#{ref}", "refs/tags/#{ref}"]
  result = `git ls-remote https://github.com/#{repository}.git #{candidates.join(" ")}`
  sha = result.lines.map { |line| line.split.first }.compact.first
  abort "Could not resolve #{repository}@#{ref} to an immutable commit" if sha.to_s.empty?

  sha
end

config = YAML.load_file(ENV.fetch("COMPATIBILITY_FILE", "ci/public-compatibility.yaml"))
provider = config.fetch("provider")
module_refs = if ENV["OPSD_MODULES_REF"].to_s.strip.empty?
  config.fetch("modules").fetch(provider).fetch("refs")
else
  [ENV.fetch("OPSD_MODULES_REF")]
end
module_refs = module_refs.map { |ref| immutable_ref(ENV.fetch("OPSD_MODULES_REPOSITORY", ""), ref) }
cli_refs = if ENV["OPSD_CLI_REF"].to_s.strip.empty?
  config.fetch("cli_refs", ["current"])
else
  [ENV.fetch("OPSD_CLI_REF")]
end.map do |ref|
  ref == "current" ? ENV.fetch("GITHUB_SHA") : immutable_ref(ENV.fetch("OPSD_CLI_REPOSITORY", ""), ref)
end
tools = config.fetch("iac_tools", %w[terraform tofu])
execution_mode = ENV.fetch("OPSD_EXECUTION_MODE", "plan")
private_gitops = ENV["OPSD_PRIVATE_GITOPS"] == "true"
scenarios = OPSd::PublicScenarioMatrix.expand(config).select do |scenario|
  scenario.fetch("execution_modes").include?(execution_mode) &&
    scenario.fetch("monitoring_persistence") == private_gitops
end

entries = cli_refs.flat_map do |cli_ref|
  module_refs.flat_map do |modules_ref|
    scenarios.flat_map do |scenario|
      Array(scenario["iac_tools"] || tools).map do |iac_tool|
        {
          "provider" => provider,
          "cli_ref" => cli_ref,
          "modules_ref" => modules_ref,
          "scenario" => scenario.fetch("id"),
          "iac_tool" => iac_tool,
          "platform_validation" => scenario.fetch("platform_validation", false),
          "kubernetes_modules_ref" => if scenario["kubernetes_modules_ref"]
                                          immutable_ref("opsd-io/modules-kubernetes", scenario.fetch("kubernetes_modules_ref"))
                                        end
        }
      end
    end
  end
end

abort "Compatibility matrix is empty" if entries.empty?
puts "matrix=#{JSON.generate({ "include" => entries })}"
