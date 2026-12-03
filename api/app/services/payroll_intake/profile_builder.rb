# frozen_string_literal: true

module PayrollIntake
  # Builds the read-only intake profile payload for a company from the
  # descriptor registry and effective operating-profile settings.
  class ProfileBuilder
    def initialize(company:, on: nil, audience: :staff)
      @company = company
      @as_of = (on || PayrollBusinessClock.today).to_date
      @audience = audience
    end

    def call
      features = CompanyFeatures.for(@company, on: @as_of)
      preloaded = features.persisted? ? features.profile : nil
      adapters = PayrollIntake::Registry.for_company(@company).map do |descriptor|
        effective = PayrollIntake::EffectiveSettings.for(
          company: @company,
          source_type: descriptor.key,
          on: @as_of,
          preloaded_profile: preloaded
        )
        descriptor.serialize(
          required_sources: effective.required_sources,
          tips_default: effective.tips_default,
          overtime_mode: effective.overtime_mode,
          workweek_alignment: effective.workweek_alignment,
          audience: @audience
        )
      end

      options = features.profile.resolved_options(on: @as_of)
      {
        "company_id" => @company.id,
        "as_of" => @as_of.iso8601,
        "hours_source" => features.hours_source,
        "intake_adapter" => features.intake_adapter,
        "settings" => {
          "tips_default" => features.tips_default,
          "overtime_mode" => options.dig("overtime", "mode"),
          "workweek_alignment" => options.dig("workweek", "alignment")
        },
        "adapters" => adapters
      }
    end
  end
end
