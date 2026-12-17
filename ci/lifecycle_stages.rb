# frozen_string_literal: true

module OPSd
  module LifecycleStages
    module_function

    def build(scenario, resolution, execution_mode:)
      upgrade = scenario.dig("metadata", "version_upgrade") || {}
      upgrade_kubernetes = resolution && upgrade.fetch("kubernetes", true)
      if upgrade_kubernetes && !resolution.fetch("kubernetes")["previous"]
        raise "DOKS upgrade coverage requires two distinct catalog versions"
      end
      stages = [{ "label" => "foundation", "kubernetes_target" => upgrade_kubernetes ? "previous" : "latest" }]
      if execution_mode == "apply" && scenario.dig("metadata", "release_smoke")
        stages << { "label" => "update-cluster-in-place", "in_place_update" => true }
      end
      if upgrade_kubernetes
        stages << { "label" => "upgrade-kubernetes", "kubernetes_target" => "latest" }
      end

      database_versions = resolution ? resolution.fetch("databases") : {}
      scenario.fetch("operations", []).each_with_index do |operation, index|
        command = operation.fetch("command")
        args = operation.fetch("args", [])
        stage = {
          "label" => operation.fetch("id", "step-#{index + 1}-#{command.join('-')}"),
          "operation" => [command, args],
          "covers" => Array(operation["covers"])
        }
        stages << stage
        next unless command.length == 3 && command.first(2) == %w[add database]

        engine = command.last
        versions = database_versions[engine]
        next unless versions

        id_option = args.index("--id")
        id = id_option ? args.fetch(id_option + 1) : "db-main"
        database = { id: id, engine: engine }
        if versions["previous"]
          stage["database_target"] = database.merge(version: "previous")
          stages << { "label" => "upgrade-#{engine}", "database_target" => database.merge(version: "latest") }
        else
          stage["database_target"] = database.merge(version: "latest")
        end
      end
      stages
    end
  end
end
