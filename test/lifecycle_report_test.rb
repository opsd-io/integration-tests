# frozen_string_literal: true

require "minitest/autorun"
require "tempfile"
require_relative "../ci/lifecycle_report"

class LifecycleReportTest < Minitest::Test
  def setup
    @report = OPSd::LifecycleReport.new
    @report.stage = 3
  end

  def test_recovery_does_not_mask_failed_destroy
    assert_raises(RuntimeError) { @report.record(:destroy) { raise "private output" } }
    @report.finish(failed: true)
    @report.record(:recovery_destroy) { true }
    @report.record(:audit) { true }
    @report.finish(failed: false)

    assert_equal "Scenario: failed (destroy, stage 3) | destroy: failed | recovery_destroy: passed | audit: passed",
                 @report.summary
  end

  def test_failed_apply_and_unverified_cleanup_are_distinct
    @report.phase = :apply
    @report.finish(failed: true)
    @report.record(:recovery_destroy) { true }
    assert_raises(RuntimeError) { @report.record(:audit) { raise "private resource IDs" } }
    @report.finish(failed: true)
    assert_equal "Scenario: failed (apply, stage 3) | destroy: not_run | recovery_destroy: passed | audit: failed",
                 @report.summary
  end

  def test_missing_audit_cannot_look_like_verified_cleanup
    @report.phase = :plan
    @report.finish(failed: true)
    assert_includes @report.summary, "audit: not_run"
  end

  def test_only_valid_revisions_and_the_engine_version_reach_the_summary
    status = Struct.new(:success?).new(true)
    outputs = ["a" * 40, "b" * 40, '{"terraform_version":"1.15.7","other":"private"}']
    Open3.stub(:capture2, ->(*, **) { [outputs.shift, status] }) do
      @report.versions("terraform", cli_root: ".", test_root: ".", modules_ref: "c" * 40)
    end
    out, = capture_io { @report.publish("terraform", destination: nil) }
    assert_includes out, "CLI #{"a" * 40} | tests #{"b" * 40} | modules #{"c" * 40} | terraform 1.15.7"
    refute_includes out, "private"
  end

  def test_unavailable_versions_do_not_hide_the_failure
    @report.phase = :setup
    @report.finish(failed: true)
    Open3.stub(:capture2, ->(*, **) { raise Errno::ENOENT }) do
      @report.versions("tofu", cli_root: ".", test_root: ".", modules_ref: "main")
    end
    out, = capture_io { @report.publish("tofu", destination: nil) }
    assert_includes out, "Scenario: failed (setup, stage 3)"
    assert_includes out, "details unavailable"
  end

  def test_step_summary_matches_the_sanitized_result
    @report.record(:destroy) { true }
    @report.record(:audit) { true }
    @report.finish(failed: false)
    Tempfile.create do |file|
      out, = capture_io { @report.publish("tofu", destination: file.path) }
      assert_equal out, file.read
      assert_includes out, "Scenario: passed | destroy: passed | recovery_destroy: not_run | audit: passed"
    end
  end
end
