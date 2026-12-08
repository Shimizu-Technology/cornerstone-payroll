# frozen_string_literal: true

# The closed list of operating profile settings an organization (firm) may
# default for its clients. Each layer resolves in order: company override,
# organization default, plan default, platform default (OperatingProfileCatalog).
# Anything not listed here can never be an organization default: the required
# profile columns, Employee app switches, locked forthcoming switches,
# company-specific uploaders, and dead options all stay per company.
#
# Overtime mode and workweek alignment are one coupled setting: a layer
# defines both or neither, so a firm default never pairs one layer's
# overtime with another layer's alignment (29 CFR 778.104).
module PlatformConfigCatalog
  VERSION = 1

  OVERTIME_PAIR = %w[overtime.mode workweek.alignment].freeze

  Option = Data.define(:key, :keys, :owning_module, :pay_calc, :validation, :help_text) do
    def coupled?
      keys.size > 1
    end

    def as_json(*)
      {
        key: key, keys: keys, owning_module: owning_module, pay_calc: pay_calc, validation: validation,
        help_text: help_text,
        settings: keys.map do |id|
          entry = OperatingProfileCatalog.fetch(id)
          { key: id, label: entry.label, type: entry.type, allowed: entry.allowed, platform_default: entry.default }
        end
      }
    end
  end

  ORG_DEFAULTABLE_KEYS = [
    Option.new(
      key: "tips.default", keys: %w[tips.default].freeze, owning_module: "core.payroll", pay_calc: true,
      validation: "One of #{OperatingProfileCatalog::TIPS_DEFAULTS.join(', ')}.",
      help_text: "How imported tips default for clients that inherit it: paid on the check, or already paid out."
    ),
    Option.new(
      key: "overtime.mode+workweek.alignment", keys: OVERTIME_PAIR, owning_module: "core.payroll", pay_calc: true,
      validation: "Set both together. Warn if offset requires Source reports (29 CFR 778.104).",
      help_text: "How overtime is determined and whether an offset pay period may proceed with a warning."
    ),
    # The payday settings propose dates for pay periods not yet created and
    # for payday edits; a stored pay date never moves when they change. So
    # they skip the pay-calculation lock (pay_calc: false), which exists for
    # values payroll reads again when it recalculates an existing period.
    Option.new(
      key: PaydayRule::RULE_SETTING, keys: [ PaydayRule::RULE_SETTING ].freeze, owning_module: "core.payroll", pay_calc: false,
      validation: "One of #{PaydayRule::RULES.join(', ')}.",
      help_text: "What happens when a scheduled payday falls on a weekend or bank holiday. A payday never changes calendar " \
        "year without staff confirming it."
    ),
    Option.new(
      key: PaydayRule::CALENDAR_SETTING, keys: [ PaydayRule::CALENDAR_SETTING ].freeze, owning_module: "core.payroll", pay_calc: false,
      validation: "One of #{BankingCalendar::CALENDARS.join(', ')}.",
      help_text: "Whether Guam-only holidays count as bank closures for paydays (fed_and_guam) or only Federal Reserve holidays (fed_only)."
    ),
    Option.new(
      key: "withholding.supplemental_method", keys: %w[withholding.supplemental_method].freeze,
      owning_module: "core.payroll", pay_calc: true,
      validation: "One of #{OperatingProfileCatalog::SUPPLEMENTAL_WITHHOLDING_METHODS.join(', ')}.",
      help_text: "How bonus and commission runs withhold income tax for clients that inherit it: flat 22%, or aggregated with regular pay."
    ),
    Option.new(
      key: "client_portal.sensitive_documents_visible", keys: %w[client_portal.sensitive_documents_visible].freeze,
      owning_module: "company.portals_and_hr", pay_calc: false, validation: "true or false.",
      help_text: "Whether client portal users can see documents marked sensitive. Applies once a client's portal is on."
    ),
    Option.new(
      key: "employee_portal.former_access_years", keys: %w[employee_portal.former_access_years].freeze,
      owning_module: "company.portals_and_hr", pay_calc: false,
      validation: "A whole number from #{OperatingProfileCatalog::FORMER_ACCESS_YEARS_RANGE.min} to " \
        "#{OperatingProfileCatalog::FORMER_ACCESS_YEARS_RANGE.max}.",
      help_text: "How many years former employees keep employee app access. Applies once a client's employee app is on."
    )
  ].freeze

  # Plan tiers define no configuration defaults yet; the layer resolves
  # through to the platform default until one does.
  PLAN_DEFAULTS = PlatformPlanCatalog::PLAN_KEYS.index_with { {}.freeze }.freeze

  SETTING_KEYS = ORG_DEFAULTABLE_KEYS.flat_map(&:keys).freeze
  PAY_CALC_KEYS = ORG_DEFAULTABLE_KEYS.select(&:pay_calc).flat_map(&:keys).freeze
  OPTION_BY_SETTING = ORG_DEFAULTABLE_KEYS.flat_map { |option| option.keys.map { |key| [ key, option ] } }.to_h.freeze

  PROVENANCE_LABELS = {
    platform: "Platform default",
    workbook: "Workbook default",
    adapter: "Adapter/Legacy settings",
    plan: "Plan default",
    firm: "Firm default",
    client: "Client override",
    legacy_pinned: "Pinned to client"
  }.freeze

  class << self
    def defaultable?(key)
      OPTION_BY_SETTING.key?(key.to_s)
    end

    def option_for(key)
      OPTION_BY_SETTING[key.to_s]
    end

    def pay_calc?(key)
      PAY_CALC_KEYS.include?(key.to_s)
    end

    def label(provenance)
      PROVENANCE_LABELS.fetch(provenance)
    end

    # The keys a change to these settings has to carry together.
    def coupled_keys(keys)
      Array(keys).flat_map { |key| option_for(key)&.keys || [ key.to_s ] }.uniq
    end

    def plan_default(plan_key, key)
      return [ false, nil ] if plan_key.blank?

      defaults = PLAN_DEFAULTS.fetch(plan_key, {})
      defaults.key?(key) ? [ true, defaults.fetch(key) ] : [ false, nil ]
    end

    def platform_default(key)
      OperatingProfileCatalog.default_for(key)
    end

    # Errors for an organization default's options, as flat setting keys.
    def validation_errors(options)
      return [ "Firm defaults must be an object of settings." ] unless options.is_a?(Hash)

      options = options.stringify_keys
      errors = (options.keys - SETTING_KEYS).map { |key| "#{key} can't be a firm default." }
      return errors if errors.any?

      present_pair = OVERTIME_PAIR & options.keys
      if present_pair.any? && present_pair.size < OVERTIME_PAIR.size
        errors << "Set Overtime calculation mode and Workweek alignment policy together."
      end
      options.each do |key, value|
        entry = OperatingProfileCatalog.fetch(key)
        valid = case entry.type
        when "boolean" then value == true || value == false
        when "enum" then value.is_a?(String) && entry.allowed.include?(value)
        when "integer" then value.is_a?(Integer) && value.between?(entry.allowed.fetch(:min), entry.allowed.fetch(:max))
        end
        errors << "#{entry.label} has an invalid value." unless valid
      end
      if errors.empty? && incompatible_pair?(options["overtime.mode"], options["workweek.alignment"])
        errors << PAIR_ERROR
      end
      errors
    end

    def incompatible_pair?(overtime, alignment)
      alignment == "warn_if_offset" && overtime != "source_reports"
    end

    def as_json_catalog
      {
        version: VERSION,
        options: ORG_DEFAULTABLE_KEYS.map(&:as_json),
        provenance_labels: PROVENANCE_LABELS.values
      }
    end
  end

  PAIR_ERROR = "Warn if offset requires Source reports (29 CFR 778.104). Set Overtime calculation mode to " \
    "Source reports, or set Workweek alignment policy to Aligned."
end
