# frozen_string_literal: true

module OPSd
  module LifecyclePlan
    PROJECT_WAIT_ADDRESS = "module.project_resources.terraform_data.wait_for_resources"

    module_function

    def verify!(plan, removed_modules:)
      raise "Lifecycle plan is incomplete or errored" if plan["complete"] == false || plan["errored"]

      # A vanished resource can appear as a fresh create in resource_changes.
      # Use resource_drift to catch it before the provider repeats the write.
      missing = Array(plan["resource_drift"]).filter_map do |resource|
        next unless resource["mode"] == "managed" && resource.fetch("change").fetch("actions").include?("delete")

        resource.fetch("address")
      end
      unless missing.empty?
        raise "Refresh reported previously managed resources missing: #{missing.join(', ')}"
      end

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
      return if unsafe.empty?

      raise "Lifecycle plan would unexpectedly remove or replace resources: #{unsafe.join(', ')}"
    end
  end
end
