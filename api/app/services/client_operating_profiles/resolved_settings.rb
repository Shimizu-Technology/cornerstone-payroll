# frozen_string_literal: true

module ClientOperatingProfiles
  # The firm-defaultable settings as the app resolves them from one profile
  # version on one date or pay period: the portal preferences and the
  # supplemental withholding method through CompanyFeatures, and the intake
  # pay-calculation settings through
  # PayrollIntake::EffectiveSettings for each intake format the company could
  # use (what payroll reads; a version 1 workbook baseline's own stored tip
  # treatment, for one, is never used). Comparing two versions' results tells
  # whether a provenance change (Reset to inherited, Adopt firm defaults)
  # would change a resolved value.
  #
  # The version may be a candidate that isn't saved yet (see .candidate).
  module ResolvedSettings
    INTAKE_FIELDS = {
      "tips.default" => :tips_default, "overtime.mode" => :overtime_mode, "workweek.alignment" => :workweek_alignment
    }.freeze

    # { "features" => { key => value }, "<source_type>" => { key => value } }
    # profile nil: the company had no saved version (the legacy profile).
    def self.values(company:, profile:, source_types:, on: nil, pay_period: nil)
      date = (on || pay_period.end_date).to_date
      features = CompanyFeatures.new(company: company, as_of: date,
        profile: profile || LegacyProfileBuilder.build(company, effective_on: date))
      feature_keys = PlatformConfigCatalog::SETTING_KEYS - INTAKE_FIELDS.keys
      result = { "features" => feature_keys.index_with { |key| features.option(key) } }
      source_types.each do |source_type|
        settings = PayrollIntake::EffectiveSettings.for(company: company, source_type: source_type, pay_period: pay_period,
          on: date, preloaded_profile: profile)
        result[source_type] = INTAKE_FIELDS.transform_values { |field| settings.public_send(field) }
      end
      result
    end

    # The keys whose resolved value differs between two results.
    def self.changed_keys(before, after)
      before.flat_map do |scope, values|
        values.keys.reject { |key| values.fetch(key) == after.fetch(scope).fetch(key) }
      end.uniq
    end

    def self.slice(result, keys)
      result.transform_values { |values| values.slice(*keys) }.reject { |_scope, values| values.empty? }
    end

    def self.source_types(company, *profiles)
      formats = profiles.map(&:effective_intake_rules_format)
      (formats + Array(company.payroll_intake_source_types).map(&:to_s) + [ BaselineSplit::SOURCE_TYPE ]).compact.uniq &
        PayrollIntake::Registry.keys
    end

    # A read-only, unsaved version that resolves as if it were saved.
    def self.candidate(previous, attributes)
      ClientOperatingProfile.instantiate(previous.attributes.merge(attributes.transform_keys(&:to_s))).tap(&:readonly!)
    end
  end
end
