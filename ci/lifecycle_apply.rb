# frozen_string_literal: true

require "json"
require "shellwords"
require_relative "command_runner"

module OPSd
  module LifecycleApply
    OVERLAY_DELAYS = [10, 20].freeze
    CLUSTER = "digitalocean_kubernetes_cluster"

    module_function

    # Re-enter the caller's full plan and validation path after a partial apply.
    # A saved plan is single-use, even when the provider rejected cluster creation.
    def run!(environment, tool, chdir:, saved_plan:, state_path:, teardown_audit:, runner:, retry_overlay:)
      attempt = 0
      vpc_id = nil
      loop do
        plan = yield
        verify_replan!(plan, vpc_id) if attempt.positive?

        begin
          command = [tool, "apply", "-input=false", "-lock=false", saved_plan.to_s]
          puts "$ #{Shellwords.join(command)}"
          runner.run!(environment, command, chdir:)
          return plan
        rescue CommandRunner::Failure => error
          delay = OVERLAY_DELAYS[attempt]
          raise unless retry_overlay && delay && cluster_create?(plan) && contention?(error.output)
          saved_plan.delete
          teardown_audit.capture(state_path)
          vpc_id = partial_vpc_id(state_path)
          raise unless vpc_id
          attempt += 1
          delay += rand(0..5)
          warn "DOKS overlay busy. Replanning in #{delay}s (retry #{attempt}/#{OVERLAY_DELAYS.size})."
          sleep(delay)
        end
      end
    end

    # The VPC must have been saved and cluster creation must still be pending.
    def partial_vpc_id(state_path)
      resources = JSON.parse(state_path.read).fetch("resources").select { |r| r["mode"] == "managed" }
      return if resources.any? { |r| r["type"] == CLUSTER && r.fetch("instances").any? }

      vpcs = resources.select { |r| r["type"] == "digitalocean_vpc" }.flat_map { |r| r.fetch("instances") }
      id = vpcs.first.dig("attributes", "id") if vpcs.size == 1
      id unless id.to_s.empty?
    rescue SystemCallError, JSON::ParserError, KeyError
      nil
    end

    def verify_replan!(plan, vpc_id)
      same_vpc = Array(plan["resource_changes"]).any? do |item|
        item["mode"] == "managed" && item["type"] == "digitalocean_vpc" &&
          item.dig("change", "actions") == ["no-op"] && item.dig("change", "before", "id") == vpc_id
      end
      return if same_vpc && cluster_create?(plan)

      raise "DOKS retry requires the original VPC and a pending cluster creation"
    end

    def cluster_create?(plan)
      Array(plan["resource_changes"]).any? do |item|
        item["mode"] == "managed" && item["type"] == CLUSTER && item.dig("change", "actions") == ["create"]
      end
    end

    # Terraform and OpenTofu decorate and wrap provider diagnostics differently.
    # Reject mixed errors and other 422 responses (including invalid CIDRs).
    def contention?(output)
      text = output.gsub(/\e\[[0-9;]*m/, "")
      return false unless text.scan(/^\s*│?\s*Error:/i).size == 1

      message = text.tr("│", " ").gsub(/\s+/, " ")
      message.match?(%r{Error: Error creating Kubernetes cluster: POST https://api\.digitalocean\.com/v2/kubernetes/clusters: 422\b}i) &&
        message.include?("code = ResourceExhausted desc = overlay create contention, retry later")
    end
  end
end
