# frozen_string_literal: true

module OPSd
  module LifecyclePlan
    PROJECT_WAIT_ADDRESS = "module.project_resources.terraform_data.wait_for_resources"

    REFRESH_DELAYS = [2, 4, 8, 16].freeze
    REFRESH_TIMEOUT = 45

    class MissingResources < RuntimeError
      attr_reader :addresses

      def initialize(addresses)
        @addresses = addresses
        labels = addresses.map { |address| address.sub(/\[".*/, "[redacted]") }
        super("Refresh reported previously managed resources missing: #{labels.join(', ')}")
      end
    end

    module_function

    # A vanished resource can appear as a fresh create in resource_changes.
    def missing_managed_addresses(plan)
      Array(plan["resource_drift"]).filter_map do |resource|
        next unless resource["mode"] == "managed" && resource.fetch("change").fetch("actions").include?("delete")

        resource.fetch("address")
      end
    end

    # The block only writes and inspects a fresh plan. Never include apply in this loop.
    def prepare!(saved_plan, removed_modules:, database_visibility:, state_path:)
      attempt = 0
      deadline = nil
      watched = []
      loop do
        plan = yield
        check_deadline!(deadline) if deadline
        begin
          verify!(plan, removed_modules:)
        rescue MissingResources => error
          saved_plan.delete
          watched |= error.addresses
          raise unless only_missing_resources?(plan) && database_visibility.recent?(watched, state_path)
        else
          verify_recovery!(plan, watched) unless watched.empty?
          return plan
        end

        # Share the same budget across API polls and repeated provider disagreements.
        deadline ||= monotonic_time + REFRESH_TIMEOUT
        loop do
          delay = REFRESH_DELAYS[attempt]
          raise "Database visibility did not stabilize after #{attempt} attempts" unless delay

          check_deadline!(deadline, delay)
          sleep(delay)
          check_deadline!(deadline)
          attempt += 1
          visible = database_visibility.visible_again?(watched, attempt:)
          check_deadline!(deadline)
          break if visible
        end
      end
    end

    def only_missing_resources?(plan)
      plan.fetch("resource_drift").all? do |item|
        item["mode"] == "managed" && item.dig("change", "actions") == ["delete"]
      end
    end

    def verify_recovery!(plan, watched)
      raise "Unexpected drift during database refresh" if Array(plan["resource_drift"]).any?

      Array(plan["resource_changes"]).each do |item|
        next unless watched.include?(item["address"]) && item.dig("change", "actions").include?("create")

        raise "Lifecycle plan would recreate a previously managed database resource"
      end
    end

    def check_deadline!(deadline, delay = 0)
      raise "Database refresh timed out" if monotonic_time + delay >= deadline
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def verify!(plan, removed_modules:)
      raise "Lifecycle plan is incomplete or errored" if plan["complete"] == false || plan["errored"]

      removal_patterns = removed_modules.map { |name| /\Amodule\.#{Regexp.escape(name)}(?:_\d+)?\./ }
      unsafe = Array(plan["resource_changes"]).filter_map do |resource|
        next unless resource["mode"] == "managed"

        actions = resource.fetch("change").fetch("actions")
        next unless actions.include?("delete") || actions.include?("forget")

        address = resource.fetch("address")
        if address == PROJECT_WAIT_ADDRESS && actions.sort == %w[create delete]
          # This local wait step has no cloud resource and reruns for a new set of URNs.
          next
        end
        next if actions == ["delete"] && removal_patterns.any? { |pattern| pattern.match?(address) }

        "#{address} (#{actions.join('/')})"
      end
      unless unsafe.empty?
        raise "Lifecycle plan would unexpectedly remove or replace resources: #{unsafe.join(', ')}"
      end

      missing = missing_managed_addresses(plan)
      raise MissingResources.new(missing) unless missing.empty?
    end
  end
end
