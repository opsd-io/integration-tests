#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"
require_relative "../ci/monitoring_persistence"

options = { timeout: 180 }
parser = OptionParser.new do |args|
  args.banner = "Usage: ruby scripts/verify_monitoring_persistence.rb --context CONTEXT --namespace NAMESPACE"
  args.on("--context NAME", "Kubernetes context for the test cluster") { |name| options[:context] = name }
  args.on("--namespace NAME", "Namespace containing the OPSd monitoring releases") { |name| options[:namespace] = name }
  args.on("--timeout SECONDS", Integer, "Readiness timeout for each restart (default: 180)") { |seconds| options[:timeout] = seconds }
  args.on("-h", "--help", "Show help") { puts args; exit }
end

begin
  parser.parse!
  unless ARGV.empty? && %i[context namespace].all? { |key| options[key] && !options[key].strip.empty? } && options[:timeout].positive?
    abort parser.to_s
  end

  token = ENV.fetch("OPSD_GRAFANA_TOKEN", "")
  abort "OPSD_GRAFANA_TOKEN is required to create, read, and delete the test dashboard." if token.strip.empty?

  cluster = OPSd::MonitoringCluster.new(**options)
  OPSd::MonitoringPersistence.new(cluster:, grafana_token: token, timeout: options[:timeout]).run
rescue StandardError => error
  abort "Monitoring persistence failed: #{error.message}"
end
