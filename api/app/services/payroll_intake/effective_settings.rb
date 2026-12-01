# frozen_string_literal: true

module PayrollIntake
  # Resolves effective per-company intake settings (tips default, overtime mode,
  # workweek alignment, and required source roles) for a given company, date or
  # pay period, and adapter source_type.
  #
  # Resolution order (reproducing existing MoSa and Spike behavior by default):
  # 1. Effective persisted ClientOperatingProfile (on pay_period.end_date or `on`)
  #    when its intake_adapter explicitly matches source_type.
  # 2. Explicit per-source overrides in companies.payroll_intake_settings[source_type].
  # 3. Registered adapter descriptor defaults (mosa_revel: paid_in_check /
  #    source_reports / warn_if_offset; spike_email: already_paid_out /
  #    weekly_split / aligned).
  # 4. OperatingProfileCatalog defaults.
  class EffectiveSettings
    UNLOADED = Object.new.freeze

    Result = Data.define(
      :source_type,
      :tips_default,
      :overtime_mode,
      :workweek_alignment,
      :required_sources,
      :source
    ) do
      def tips_already_paid_default?
        tips_default == "already_paid_out"
      end

      def source_reports_overtime?
        overtime_mode == "source_reports"
      end

      # Per 29 CFR 778.104, misaligned pay periods are only permissible when
      # the source itself reports overtime AND the client's workweek alignment
      # policy is warn_if_offset. Computed overtime modes or aligned policy
      # always require complete, aligned 7-day legal workweeks.
      def allow_misaligned_workweek?
        source_reports_overtime? && workweek_alignment == "warn_if_offset"
      end

      def to_evidence
        {
          "source_type" => source_type,
          "tips_default" => tips_default,
          "overtime_mode" => overtime_mode,
          "workweek_alignment" => workweek_alignment,
          "required_sources" => required_sources,
          "source" => source
        }
      end
    end

    def self.preload_profiles(company_ids, on: nil)
      ids = Array(company_ids).compact.uniq
      return {} if ids.empty?

      as_of = (on || PayrollBusinessClock.today).to_date
      ClientOperatingProfile
        .active_on(as_of)
        .where(company_id: ids)
        .each_with_object({}) do |profile, acc|
          acc[profile.company_id] ||= profile
        end
    end

    def self.for(company:, source_type:, pay_period: nil, on: nil, period_start: nil, preloaded_profile: UNLOADED)
      new(
        company: company,
        source_type: source_type,
        pay_period: pay_period,
        on: on,
        period_start: period_start,
        preloaded_profile: preloaded_profile
      ).resolve
    end

    def initialize(company:, source_type:, pay_period: nil, on: nil, period_start: nil, preloaded_profile: UNLOADED)
      @company = company
      @source_type = source_type.to_s
      @pay_period = pay_period
      @as_of = (on || pay_period&.end_date || PayrollBusinessClock.today).to_date
      @period_start = (period_start || pay_period&.start_date)&.to_date
      @preloaded_profile = preloaded_profile
    end

    def resolve
      descriptor = PayrollIntake::Registry.find(@source_type)
      features = resolved_features

      if use_operating_profile?(features)
        configured_required = features.option("intake.required_sources")
        required = configured_required.nil? ? @company.payroll_intake_required_sources(@source_type) : Array(configured_required).map(&:to_s)
        return Result.new(
          source_type: @source_type,
          tips_default: features.tips_default,
          overtime_mode: features.overtime_mode,
          workweek_alignment: features.workweek_alignment,
          required_sources: required,
          source: "operating_profile"
        )
      end

      per_source = @company.payroll_intake_settings.to_h[@source_type].to_h
      # How a client pays tips is a fact about the business, not the file
      # format: when the saved profile describes another format, its tip
      # setting still beats the hours workbook's default (a client that pays
      # tips out daily does so whether hours arrive by email or in the
      # workbook). Other formats keep their own defaults.
      tips = per_source["tips_default"].presence ||
        saved_profile_tips_default(features) ||
        descriptor&.tips_default ||
        OperatingProfileCatalog.default_for("tips.default")
      overtime = per_source["overtime_mode"].presence ||
        period_totals_overtime_default ||
        descriptor&.overtime_mode ||
        OperatingProfileCatalog.default_for("overtime.mode")
      alignment = per_source["workweek_alignment"].presence ||
        (overtime.to_s == "source_reports" ? "warn_if_offset" : OperatingProfileCatalog.default_for("workweek.alignment"))
      has_company_override = per_source.slice("tips_default", "overtime_mode", "workweek_alignment").values.any?(&:present?)
      profile_tips = per_source["tips_default"].blank? && saved_profile_tips_default(features).present?

      Result.new(
        source_type: @source_type,
        tips_default: tips.to_s,
        overtime_mode: overtime.to_s,
        workweek_alignment: alignment.to_s,
        required_sources: @company.payroll_intake_required_sources(@source_type),
        source: has_company_override ? "company_intake_settings" : profile_tips ? "operating_profile_tips" : "adapter_descriptor"
      )
    end

    private

    def resolved_features
      return CompanyFeatures.for(@company, on: @as_of) if @preloaded_profile.equal?(UNLOADED)
      return nil if @preloaded_profile.nil?

      CompanyFeatures.new(company: @company, profile: @preloaded_profile, as_of: @as_of)
    end

    # The tip treatment saved on a profile for another upload format. A manual
    # or connected-hours profile (no format) only overrides the format's
    # default when it says tips are already paid out; its backfilled
    # "paid in check" default is not a choice anyone made.
    def saved_profile_tips_default(features)
      return nil unless @source_type == "cornerstone_workbook" && features&.persisted?

      saved = features.profile.options.to_h.dig("tips", "default").presence
      return saved if features.intake_adapter.present?

      saved if saved == "already_paid_out"
    end

    # Semimonthly and monthly periods don't line up with 7-day workweeks, so
    # Payroll can't work out overtime from them (29 CFR 778.104). The hours
    # workbook asks those clients for Regular and Overtime Hours, so with no
    # saved choice the workbook's overtime is what the client reports. A saved
    # per-source overtime mode is still used, and still refused if it doesn't fit.
    def period_totals_overtime_default
      return nil unless @source_type == "cornerstone_workbook"

      # Same rule as WorkweekEvidence: a period's schedule is the one in effect
      # on its first day, so the template and staff review always agree.
      frequency = PayrollIntake::WorkweekEvidence.pay_frequency_for(pay_period: @pay_period, company: @company, start_date: @period_start || @as_of)
      "source_reports" if frequency.in?(%w[semimonthly monthly])
    end

    def use_operating_profile?(features)
      return false unless features&.persisted?

      features.intake_adapter == @source_type
    end
  end
end
