# frozen_string_literal: true

module OPSd
  module DoksRegion
    module_function

    # Only the private workflow can select a region for a cloud lifecycle.
    def profile_region(mode, scenario, selected = ENV["OPSD_DOKS_REGION"])
      return "fra1" unless mode == "apply" && scenario.dig("metadata", "doks_node_size")
      return "fra1" if selected.to_s.empty?

      raise "Invalid DOKS region" unless selected.match?(/\A[a-z]{3}[0-9]+\z/)

      selected
    end

    def verify!(manifest, region, expected_size)
      raise "Generated manifest did not use DOKS region #{region}" unless manifest.dig("metadata", "region") == region

      group = manifest.fetch("spec").fetch("compute_groups").first
      actual = group.fetch("config", {}).fetch("node_size") { group.fetch("profile") }
      raise "DOKS node size differs from the checked size #{expected_size}" unless actual == expected_size
    end
  end
end
