# frozen_string_literal: true

# Runtime hosting region parity check for Tax Practice compliance (p4.01).
#
# Reads only region env vars (never secrets):
# - TAX_STORAGE_REGION
# - TAX_BACKUP_S3_REGION
# - UPLOAD_SCAN_REGION
# - TAX_DATABASE_REGION (optional)
# - RENDER_REGION (optional)
#
# Classifies each configured region as "us", "non_us", or "unset" and evaluates
# parity against an organization's TaxPracticeSetting:
# - Demo organizations (demo: true) are always exempt / advisory-only.
# - Live organizations with hosting_region_policy == "us_only" fail closed if
#   any configured live Tax region is non-US or mismatches expected_*_region.
# - Live organizations with "us_preferred_interim_apac" or "custom" pass while
#   still exposing per-component region classification and expected-region parity.
class TaxComplianceRegionCheck
  US_REGION_PATTERN = /\A(?:aws-)?us-(?:gov-)?[a-z]+-\d+\z/i
  US_NAMED_REGIONS = %w[oregon ohio virginia us-west us-east us-central].freeze

  COMPONENTS = [
    { key: :storage, env_var: "TAX_STORAGE_REGION", expected_attr: :expected_storage_region, required_for_live_us_only: true },
    { key: :backup, env_var: "TAX_BACKUP_S3_REGION", expected_attr: :expected_backup_region, required_for_live_us_only: true },
    { key: :scan, env_var: "UPLOAD_SCAN_REGION", expected_attr: :expected_scan_region, required_for_live_us_only: true },
    { key: :database, env_var: "TAX_DATABASE_REGION", expected_attr: :expected_database_region, required_for_live_us_only: true },
    { key: :compute, env_var: "RENDER_REGION", expected_attr: nil, required_for_live_us_only: false }
  ].freeze

  Result = Data.define(:policy, :demo_exempt, :status, :passed, :mismatches, :components) do
    def passed?
      passed == true
    end

    def summary
      return "Exempt for demo organization" if demo_exempt
      return "All configured Tax regions match policy (#{policy})" if passed?

      mismatches.join("; ")
    end

    def detail
      configured = components.values.select { |entry| entry[:actual].present? }
      return "no live Tax regions configured" if configured.empty?

      configured.map { |entry| "#{entry[:env_var]}=#{entry[:actual]}" }.join(", ")
    end

    def as_json(*)
      {
        policy: policy,
        demo_exempt: demo_exempt,
        status: status,
        passed: passed?,
        mismatches: mismatches,
        components: components
      }
    end
  end

  def self.classify_region(value)
    normalized = normalize_region(value)
    return "unset" if normalized.nil?
    return "us" if US_REGION_PATTERN.match?(normalized) || US_NAMED_REGIONS.include?(normalized)

    "non_us"
  end

  def self.normalize_region(value)
    value.to_s.strip.downcase.presence
  end

  def self.evaluate(setting: TaxPracticeSetting.new, env: ENV, demo: false, require_configured: !Rails.env.local?)
    policy = setting.hosting_region_policy.presence || "us_only"
    mismatches = []
    components = {}

    COMPONENTS.each do |spec|
      actual = normalize_region(env[spec[:env_var]])
      expected = spec[:expected_attr] ? normalize_region(setting.public_send(spec[:expected_attr])) : nil
      classification = classify_region(actual)
      matches_expected = if actual.nil? || expected.nil?
        nil
      else
        actual == expected
      end

      if policy == "us_only"
        if actual.present?
          if classification != "us"
            mismatches << "#{spec[:env_var]} (#{actual}) is outside the United States under us_only policy"
          elsif expected.present? && actual != expected
            mismatches << "#{spec[:env_var]} (#{actual}) does not match expected region #{expected}"
          end
        elsif require_configured && spec[:required_for_live_us_only]
          mismatches << "#{spec[:env_var]} is not set (required under us_only policy for live organizations)"
        end
      end

      components[spec[:key]] = {
        env_var: spec[:env_var],
        actual: actual,
        expected: expected,
        classification: classification,
        matches_expected: matches_expected
      }
    end

    if demo
      Result.new(
        policy: policy,
        demo_exempt: true,
        status: "exempt_demo",
        passed: true,
        mismatches: mismatches,
        components: components
      )
    else
      compliant = mismatches.empty?
      Result.new(
        policy: policy,
        demo_exempt: false,
        status: compliant ? "compliant" : "mismatch",
        passed: compliant,
        mismatches: mismatches,
        components: components
      )
    end
  end
end
