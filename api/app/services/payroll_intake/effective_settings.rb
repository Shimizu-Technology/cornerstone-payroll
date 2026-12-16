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
  # 3. Pay-schedule-specific overtime defaults for the hours workbook, then
  #    registered adapter descriptor defaults.
  # 4. OperatingProfileCatalog defaults.
  # A workbook profile without a saved overtime mode also uses the
  # pay-schedule-specific default, after any per-source override.
  #
  # A profile version an admin unpinned from its legacy resolution (Adopt firm
  # defaults, Reset to inherited) resolves tips and the overtime pair through
  # PlatformConfigResolver: its explicit overrides, the workbook schedule
  # marker, then the organization, plan and platform defaults on the period's
  # end date. Legacy-pinned versions, the version 1 workbook baseline, and
  # companies without a matching profile resolve exactly as before. provenance
  # names the layer each value came from (PlatformConfigCatalog labels).
  class EffectiveSettings
    UNLOADED = Object.new.freeze

    Result = Data.define(
      :source_type,
      :tips_default,
      :overtime_mode,
      :workweek_alignment,
      :required_sources,
      :source,
      :provenance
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

      def provenance_label(key)
        PlatformConfigCatalog.label(provenance.fetch(key.to_s))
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

    # Period totals don't identify the hours in each full legal workweek.
    # These workbooks ask the source for regular and overtime hours separately.
    def self.period_totals_workbook_defaults(company:, source_type:, start_date:, pay_period: nil)
      return unless source_type == "cornerstone_workbook"

      frequency = WorkweekEvidence.pay_frequency_for(pay_period: pay_period, company: company, start_date: start_date)
      return unless frequency.in?(%w[semimonthly monthly])

      configured_workbook_defaults(company, "source_reports")
    end

    def self.legacy_workbook_defaults(company:, start_date:, pay_period: nil)
      period_totals_workbook_defaults(company: company, source_type: "cornerstone_workbook", start_date: start_date, pay_period: pay_period) ||
        configured_workbook_defaults(company, "weekly_split")
    end

    def self.configured_workbook_defaults(company, default_mode)
      source_type = "cornerstone_workbook"
      per_source = company.payroll_intake_settings.to_h[source_type].to_h
      overtime = per_source["overtime_mode"].presence || default_mode
      {
        overtime_mode: overtime,
        workweek_alignment: per_source["workweek_alignment"].presence || default_workweek_alignment(overtime)
      }
    end
    private_class_method :configured_workbook_defaults

    # What a setting resolves to once a version inherits it (Reset to
    # inherited): the resolver's inherited layer, except that an overtime pair
    # no firm or plan default sets keeps the period-totals workbook schedule,
    # as resolve does, instead of the platform default.
    def self.inherited_value(company:, source_type:, resolver:, key:, on:)
      inherited = resolver.inherited(key).value
      return inherited unless PlatformConfigCatalog::OVERTIME_PAIR.include?(key) &&
        resolver.inherited("overtime.mode").provenance == :platform

      defaults = period_totals_workbook_defaults(company: company, source_type: source_type, start_date: on)
      return inherited unless defaults

      key == "overtime.mode" ? defaults.fetch(:overtime_mode) : defaults.fetch(:workweek_alignment)
    end

    def self.default_workweek_alignment(overtime_mode)
      overtime_mode == "source_reports" ? "warn_if_offset" : OperatingProfileCatalog.default_for("workweek.alignment")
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
      # Before the first edit, the workbook used its period schedule and
      # company-level overrides. Preserve that resolution for the baseline.
      features = nil if @source_type == "cornerstone_workbook" && features&.profile&.legacy_workbook_baseline?

      if use_operating_profile?(features)
        configured_required = features.option("intake.required_sources")
        required = configured_required.nil? ? @company.payroll_intake_required_sources(@source_type) : Array(configured_required).map(&:to_s)
        profile_options = features.profile.options.to_h
        resolver = features.config_resolver
        # An unpinned version no layer gives an overtime mode keeps the
        # period-totals workbook schedule (semimonthly and monthly need
        # source-reported overtime) instead of the platform default.
        layered_schedule = resolver.layered? && resolver.resolve("overtime.mode").provenance == :platform
        workbook_defaults = if features.profile.inherits_legacy_workbook_defaults?
          self.class.legacy_workbook_defaults(company: @company, start_date: @period_start || @as_of, pay_period: @pay_period)
        elsif (!resolver.layered? && profile_options.dig("overtime", "mode").blank?) || layered_schedule
          period_totals_workbook_defaults
        end
        stored_alignment = profile_options.dig("workweek", "alignment").presence unless layered_schedule
        alignment = if workbook_defaults
          stored_alignment || workbook_defaults.fetch(:workweek_alignment)
        else
          features.workweek_alignment
        end
        pair_provenance = workbook_defaults ? :workbook : resolver.resolve("overtime.mode").provenance
        alignment_provenance = if workbook_defaults && stored_alignment
          resolver.resolve("workweek.alignment").provenance
        else
          pair_provenance
        end
        return Result.new(
          source_type: @source_type,
          tips_default: features.tips_default,
          overtime_mode: workbook_defaults&.fetch(:overtime_mode) || features.overtime_mode,
          workweek_alignment: alignment,
          required_sources: required,
          source: "operating_profile",
          provenance: {
            "tips.default" => resolver.resolve("tips.default").provenance,
            "overtime.mode" => pair_provenance,
            "workweek.alignment" => alignment_provenance
          }
        )
      end

      per_source = @company.payroll_intake_settings.to_h[@source_type].to_h
      # How a client pays tips is a fact about the business, not the file
      # format: when the saved profile describes another format, its tip
      # setting still beats the hours workbook's default (a client that pays
      # tips out daily does so whether hours arrive by email or in the
      # workbook). Other formats keep their own defaults.
      saved_tips = saved_profile_tips_default(features)
      descriptor_provenance = @source_type == "cornerstone_workbook" ? :workbook : :adapter
      tips, tips_provenance = first_layer(
        [ per_source["tips_default"].presence, :adapter ],
        [ saved_tips, saved_tips && saved_profile_tips_provenance(features) ],
        [ descriptor&.tips_default, descriptor_provenance ],
        [ OperatingProfileCatalog.default_for("tips.default"), :platform ]
      )
      overtime, overtime_provenance = first_layer(
        [ per_source["overtime_mode"].presence, :adapter ],
        [ period_totals_workbook_defaults&.fetch(:overtime_mode), :workbook ],
        [ descriptor&.overtime_mode, descriptor_provenance ],
        [ OperatingProfileCatalog.default_for("overtime.mode"), :platform ]
      )
      alignment, alignment_provenance = first_layer(
        [ per_source["workweek_alignment"].presence, :adapter ],
        # Source-reported overtime implies warn-if-offset; any other mode takes
        # the platform default alignment.
        [ ("warn_if_offset" if overtime.to_s == "source_reports"), overtime_provenance ],
        [ OperatingProfileCatalog.default_for("workweek.alignment"), :platform ]
      )
      has_company_override = per_source.slice("tips_default", "overtime_mode", "workweek_alignment").values.any?(&:present?)
      profile_tips = per_source["tips_default"].blank? && saved_tips.present?

      Result.new(
        source_type: @source_type,
        tips_default: tips.to_s,
        overtime_mode: overtime.to_s,
        workweek_alignment: alignment.to_s,
        required_sources: @company.payroll_intake_required_sources(@source_type),
        source: has_company_override ? "company_intake_settings" : profile_tips ? "operating_profile_tips" : "adapter_descriptor",
        provenance: {
          "tips.default" => tips_provenance,
          "overtime.mode" => overtime_provenance,
          "workweek.alignment" => alignment_provenance
        }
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
    #
    # A version unpinned from its legacy resolution offers its resolved
    # layered tip treatment instead of the raw stored value (the same filter
    # applies), so the badge on the profile matches what payroll uses.
    def saved_profile_tips_default(features)
      return nil unless @source_type == "cornerstone_workbook" && features&.persisted?

      saved = if unpinned_derived_version?(features)
        features.tips_default.presence
      else
        features.profile.options.to_h.dig("tips", "default").presence
      end
      return saved if features.profile.effective_intake_rules_format.present?

      saved if saved == "already_paid_out"
    end

    def saved_profile_tips_provenance(features)
      return :legacy_pinned unless unpinned_derived_version?(features)

      features.config_resolver.resolve("tips.default").provenance
    end

    def unpinned_derived_version?(features)
      features.profile.version > 1 && features.config_resolver.layered?
    end

    def first_layer(*candidates)
      candidates.find { |value, _provenance| !value.nil? }
    end

    def period_totals_workbook_defaults
      # Prefer the period's retained schedule. A caller with dates alone uses
      # the schedule in effect on the first day.
      self.class.period_totals_workbook_defaults(company: @company, source_type: @source_type,
        pay_period: @pay_period, start_date: @period_start || @as_of)
    end

    def use_operating_profile?(features)
      return false unless features&.persisted?

      features.profile.effective_intake_rules_format == @source_type
    end
  end
end
