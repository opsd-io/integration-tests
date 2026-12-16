# frozen_string_literal: true

require "open3"
require "json"

module OPSd
  # The first failure and the outcome of emergency cleanup are independent.
  # Only controlled labels and counters belong in the shareable summary.
  class LifecycleReport
    attr_accessor :phase, :stage

    def initialize
      @phase = :setup
      @stage = 0
      @results = {}
    end

    def record(step)
      @phase = step
      @results[step] = :failed
      result = yield
      @results[step] = :passed
      result
    end

    def finish(failed:)
      @first_failure ||= [@phase, @stage] if failed
    end

    def summary
      phase, stage = @first_failure
      outcome = phase ? "failed (#{phase}, stage #{stage})" : "passed"
      lines = ["Scenario: #{outcome}"]
      %i[destroy recovery_destroy audit].each do |step|
        lines << "#{step}: #{@results.fetch(step, :not_run)}"
      end
      lines.join(" | ")
    end

    def versions(engine, cli_root:, test_root:, modules_ref:)
      cli, tests = [cli_root, test_root].map do |root|
        sha, status = Open3.capture2("git", "-C", root.to_s, "rev-parse", "HEAD", err: File::NULL)
        status.success? && sha.strip.match?(/\A[0-9a-f]{40}\z/) ? sha.strip : "unknown"
      end
      modules = modules_ref.match?(/\A[0-9a-f]{40}\z/) ? modules_ref : "unresolved"
      raw, status = Open3.capture2({ "CHECKPOINT_DISABLE" => "1" }, engine, "version", "-json", err: File::NULL)
      version = status.success? && JSON.parse(raw)["terraform_version"]
      version = "unknown" unless version.to_s.match?(/\A\d+\.\d+\.\d+\z/)
      @versions = "CLI #{cli} | tests #{tests} | modules #{modules} | #{engine} #{version}"
    rescue JSON::ParserError, SystemCallError, TypeError
      @versions = "Revision or engine details unavailable"
    end

    def publish(engine, destination: ENV["GITHUB_STEP_SUMMARY"])
      text = ["DOKS #{engine} — #{summary}", @versions].compact.join("\n\n")
      puts text
      File.open(destination, "a") { |io| io.puts(text) } unless destination.to_s.empty?
    rescue SystemCallError
      warn "Could not append the DOKS result to the step summary"
    end
  end
end
