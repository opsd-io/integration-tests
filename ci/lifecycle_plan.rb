# frozen_string_literal: true

module OPSd
  module LifecyclePlan
    PROJECT_WAIT_ADDRESS = "module.project_resources.terraform_data.wait_for_resources"

    REFRESH_DELAYS = [2, 4, 8, 16].freeze
    REFRESH_TIMEOUT = 45

    # A successful in-place version change can precede the provider reporting
    # "upgrading". Only the cluster upgraded by this run can explain that drift.
    DoksUpgrade = Data.define(:address, :id, :source, :version) do
      def self.from_plan(plan)
        clusters = Array(plan["resource_changes"]).select do |item|
          item["mode"] == "managed" && item["type"] == "digitalocean_kubernetes_cluster"
        end
        return unless clusters.size == 1

        cluster = clusters.first
        change = cluster.fetch("change")
        return unless change["actions"] == ["update"]

        id = change.dig("before", "id")
        previous = change.dig("before", "version")
        target = change.dig("after", "version")
        return if id.to_s.empty? || previous.to_s.empty? || target.to_s.empty? || previous == target
        return unless change.dig("after", "id") == id

        new(cluster.fetch("address"), id, previous, target)
      end

      def status_only?(drift)
        return false unless same_cluster?(drift) && drift.dig("change", "actions") == ["update"]

        before, after = drift.fetch("change").values_at("before", "after")
        return false unless before.is_a?(Hash) && after.is_a?(Hash)
        return false unless before["id"] == id && before["version"] == version

        transition = [before["status"], after["status"]]
        return false unless transition == %w[running upgrading] || transition == %w[upgrading running]

        before.except("status") == after.except("status")
      end

      def unchanged?(plan)
        matches = Array(plan["resource_changes"]).select { |item| same_cluster?(item) }
        return false unless matches.size == 1

        change = matches.first.fetch("change")
        return false unless change["actions"] == ["no-op"]

        %w[before after].all? do |side|
          change.dig(side, "id") == id && change.dig(side, "version") == version
        end
      end

      private

      def same_cluster?(item)
        item["mode"] == "managed" && item["type"] == "digitalocean_kubernetes_cluster" && item["address"] == address
      end
    end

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
    def prepare!(saved_plan, removed_modules:, database_visibility:, state_path:, doks_upgrade: nil)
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
          raise unless only_missing_resources?(plan, doks_upgrade) && database_visibility.recent?(watched, state_path)
        else
          verify_recovery!(plan, watched, doks_upgrade) unless watched.empty?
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

    def recovery_drift(plan, doks_upgrade)
      drift = Array(plan["resource_drift"])
      return drift unless doks_upgrade

      # Check the proposed action on every replan even if the status has settled.
      raise "Expected the upgraded DOKS cluster to remain unchanged during database refresh" unless doks_upgrade.unchanged?(plan)

      drift.reject { |item| doks_upgrade.status_only?(item) }
    end

    def only_missing_resources?(plan, doks_upgrade)
      recovery_drift(plan, doks_upgrade).all? do |item|
        item["mode"] == "managed" && item.dig("change", "actions") == ["delete"]
      end
    end

    def verify_recovery!(plan, watched, doks_upgrade)
      raise "Unexpected drift during database refresh" if recovery_drift(plan, doks_upgrade).any?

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
