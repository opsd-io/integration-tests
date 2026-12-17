# frozen_string_literal: true

require "digest"
require "json"

module OPSd
  module ResourceName
    # The CLI appends resource-specific suffixes (up to 18 characters) to the
    # manifest name, so leave room for those suffixes within DigitalOcean's
    # 63-character resource-name limit.
    MAX_LENGTH = 45

    module_function

    def job_id(scenario:, engine:, cli_ref:, modules_ref:, env: ENV)
      parts = [env["GITHUB_REPOSITORY"], env.fetch("GITHUB_RUN_ID", Process.pid.to_s),
               env.fetch("GITHUB_RUN_ATTEMPT", "1"), env.fetch("OPSD_MATRIX_INDEX", "0"),
               scenario, engine, cli_ref, modules_ref, env["OPSD_PUBLIC_KUBERNETES_MODULES_REF"]]
      Digest::SHA256.hexdigest(JSON.generate(parts))[0, 20]
    end

    def bounded(base_name, labels, max_length: MAX_LENGTH)
      candidate = ([base_name] + labels).join("-")
      return candidate if candidate.length <= max_length

      digest = Digest::SHA256.hexdigest(candidate)[0, 16]
      prefix_length = max_length - digest.length - 1
      prefix = candidate[0, prefix_length].sub(/-+\z/, "")
      "#{prefix}-#{digest}"
    end
  end
end
