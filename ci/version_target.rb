# frozen_string_literal: true

require "yaml"

module OPSd
  module VersionTarget
    module_function

    def apply!(manifest_path, resolution, kubernetes: nil, database: nil)
      return unless resolution && (kubernetes || database)

      manifest = YAML.load_file(manifest_path)
      if kubernetes
        kubernetes_version = resolution.fetch("kubernetes").fetch(kubernetes)
        Array(manifest.dig("spec", "compute_groups")).each do |group|
          config = group["config"]
          config["kubernetes_version"] = kubernetes_version if config.is_a?(Hash) && config.key?("kubernetes_version")
        end
      end

      if database
        entry = Array(manifest.dig("spec", "databases")).find do |item|
          item["id"] == database.fetch(:id) && item["engine"] == database.fetch(:engine)
        end
        raise "Database #{database.fetch(:id)} not found for version selection" unless entry

        entry["version"] = resolution.fetch("databases").fetch(entry.fetch("engine")).fetch(database.fetch(:version))
      end
      File.write(manifest_path, YAML.dump(manifest))
    end
  end
end
