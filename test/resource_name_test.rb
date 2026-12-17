# frozen_string_literal: true

require "minitest/autorun"

require_relative "../ci/resource_name"

class ResourceNameTest < Minitest::Test
  def test_keeps_short_names_unchanged
    assert_equal "scenario-terraform-123", OPSd::ResourceName.bounded("scenario", %w[terraform 123])
  end

  def test_limits_long_names_and_keeps_distinct_inputs_unique
    first = OPSd::ResourceName.bounded("kubernetes-foundation", ["terraform", "cli-v2-0-0", "modules-main", "35225642401", "1"])
    second = OPSd::ResourceName.bounded("kubernetes-foundation", ["tofu", "cli-v2-0-0", "modules-main", "35225642401", "1"])

    assert_operator first.length, :<=, OPSd::ResourceName::MAX_LENGTH
    assert_operator second.length, :<=, OPSd::ResourceName::MAX_LENGTH
    %w[-database-postgres -database-mysql -valkey -vpc -load-balancer -droplet -bucket -registry].each do |suffix|
      assert_operator "#{first}#{suffix}".length, :<=, 63
    end
    refute_equal first, second
    assert_match(/\A[a-z0-9-]+\z/, first)
  end

  def test_job_identity_includes_the_entire_matrix_entry_and_attempt
    env = { "GITHUB_RUN_ID" => "101", "GITHUB_RUN_ATTEMPT" => "1", "OPSD_MATRIX_INDEX" => "0" }
    options = { scenario: "lifecycle", engine: "terraform", cli_ref: "a" * 40, modules_ref: "b" * 40, env: }
    variants = [options, options.merge(engine: "tofu"), options.merge(scenario: "smoke"),
                options.merge(cli_ref: "a" * 39 + "b"), options.merge(modules_ref: "b" * 39 + "a")]
    env.each_key { |key| variants << options.merge(env: env.merge(key => "2")) }
    names = variants.map do |variant|
      job = OPSd::ResourceName.job_id(**variant)
      name = OPSd::ResourceName.bounded("kubernetes-foundation-kubernetes", [variant[:engine], job])
      assert_operator "#{name}-database-postgres".length, :<=, 63
      name
    end
    assert_equal names.size, names.uniq.size
    assert_equal OPSd::ResourceName.job_id(**options), OPSd::ResourceName.job_id(**options)
  end
end
