# frozen_string_literal: true

# Resolves the settings in PlatformConfigCatalog::ORG_DEFAULTABLE_KEYS for one
# operating profile version on one date, with where each value came from.
#
# A legacy-pinned version (every existing and baseline version, and the
# legacy profile built for a company with no saved version) keeps its
# pre-platform resolution: its own stored options. Only a version an admin
# explicitly unpinned (Adopt firm defaults, or Reset to inherited) inherits:
#   1. a setting it explicitly overrides (explicit_override_keys)
#   2. for overtime and workweek, the workbook schedule defaults marker
#   3. the organization's default in effect on the date
#   4. the company plan's default
#   5. the platform default (OperatingProfileCatalog)
# Overtime mode and workweek alignment resolve together from one layer.
#
# PayrollIntake::EffectiveSettings and CompanyFeatures read through this, so
# the provenance shown on the operating profile matches what payroll uses.
class PlatformConfigResolver
  Resolution = Data.define(:key, :value, :provenance) do
    def label
      PlatformConfigCatalog.label(provenance)
    end
  end

  UNLOADED = Object.new.freeze

  attr_reader :company, :profile, :as_of

  # organization_default: the organization default to resolve against instead
  # of the one stored for the date (a proposed save's what-if), or nil for none.
  def initialize(company:, profile:, as_of:, organization_default: UNLOADED)
    @company = company
    @profile = profile
    @as_of = as_of.to_date
    @organization_default = organization_default
  end

  def layered?
    profile.persisted? && profile.legacy_pinned == false
  end

  def applies?(key)
    layered? && PlatformConfigCatalog.defaultable?(key)
  end

  def explicit?(key)
    keys = Array(profile.explicit_override_keys)
    PlatformConfigCatalog.coupled_keys([ key ]).any? { |coupled| keys.include?(coupled) }
  end

  # Whether this version takes the setting from a layer above the company.
  def inherits?(key)
    return false unless applies?(key)
    return false if explicit?(key)
    return false if payday_baseline?(key)

    !(workbook_pair?(key) && profile.inherits_legacy_workbook_defaults?)
  end

  def resolve(key)
    key = key.to_s
    raise ArgumentError, "#{key} is not an organization-defaultable setting" unless PlatformConfigCatalog.defaultable?(key)
    return Resolution.new(key: key, value: stored(key), provenance: legacy_provenance(key)) unless layered?
    return Resolution.new(key: key, value: stored(key), provenance: :client) if explicit?(key)
    if workbook_pair?(key) && profile.inherits_legacy_workbook_defaults?
      return Resolution.new(key: key, value: stored(key), provenance: :workbook)
    end
    # A company that predates the payday rule keeps its stored baseline until
    # staff choose a rule for it, even when it inherits firm defaults.
    return Resolution.new(key: key, value: company.payday_rule_baseline_on(as_of), provenance: :legacy_pinned) if payday_baseline?(key)

    inherited(key)
  end

  # Layers 3 to 5 alone, for a setting the version inherits.
  def inherited(key)
    default = organization_default
    if default&.defines?(key)
      return Resolution.new(key: key, value: default.value_for(key), provenance: :firm)
    end

    found, value = PlatformConfigCatalog.plan_default(plan_key(key), key)
    return Resolution.new(key: key, value: value, provenance: :plan) if found

    Resolution.new(key: key, value: PlatformConfigCatalog.platform_default(key), provenance: :platform)
  end

  def resolve_all
    PlatformConfigCatalog::SETTING_KEYS.index_with { |key| resolve(key) }
  end

  def organization_default
    return @organization_default unless @organization_default.equal?(UNLOADED)

    @organization_default = OrganizationConfigDefault.for_date(company.organization_id, as_of)
  end

  private

  def payday_baseline?(key)
    key.to_s == PaydayRule::RULE_SETTING && company.payday_rule_baseline_on(as_of).present?
  end

  def workbook_pair?(key)
    PlatformConfigCatalog::OVERTIME_PAIR.include?(key)
  end

  def stored(key)
    profile.option_value(key, on: as_of)
  end

  # A saved pinned version keeps its own value; the legacy profile built for a
  # company with no saved version reads as the platform default unless the
  # company's legacy settings say otherwise.
  def legacy_provenance(key)
    return :legacy_pinned if profile.persisted?

    stored(key) == PlatformConfigCatalog.platform_default(key) ? :platform : :adapter
  end

  # Plans define no configuration defaults yet, so most reads never need the
  # company's entitlements.
  def plan_key(key)
    return nil unless PlatformConfigCatalog::PLAN_DEFAULTS.values.any? { |defaults| defaults.key?(key) }

    @plan_key ||= PlatformEntitlements.for_company(company).plan_key
  end
end
