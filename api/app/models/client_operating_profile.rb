# frozen_string_literal: true

class ClientOperatingProfile < ApplicationRecord
  OFFERINGS = OperatingProfileCatalog::OFFERINGS
  HOURS_SOURCES = OperatingProfileCatalog::HOURS_SOURCES

  belongs_to :company
  belongs_to :changed_by, class_name: "User", optional: true

  before_validation :normalize_attributes

  validates :effective_on, presence: true, uniqueness: { scope: :company_id }
  validates :version, presence: true,
                      numericality: { only_integer: true, greater_than_or_equal_to: 1 },
                      uniqueness: { scope: :company_id }
  validates :offering, inclusion: { in: OFFERINGS }
  validates :hours_source, inclusion: { in: HOURS_SOURCES }
  validates :client_portal_enabled, inclusion: { in: [ true, false ] }
  validates :employee_portal_enabled, inclusion: { in: [ true, false ] }
  validates :legacy_pinned, inclusion: { in: [ true, false ] }

  validate :ends_on_not_before_effective_on
  validate :intake_adapter_matches_hours_source
  validate :no_overlapping_versions
  validate :options_valid_against_catalog
  validate :locked_switches_off
  validate :lifecycle_mode_activation_blockers_must_be_hash
  validate :explicit_override_keys_must_name_settings

  after_commit { TenantSubdomainRegistry.invalidate! }

  scope :active_on, ->(date) {
    resolved_date = date.to_date
    where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", resolved_date, resolved_date)
      .order(effective_on: :desc, version: :desc)
  }

  scope :history_order, -> { order(effective_on: :desc, version: :desc, id: :desc) }

  def self.for_date(company_id, date = PayrollBusinessClock.today)
    active_on(date).find_by(company_id: company_id)
  end

  def effective_intake_rules_format
    intake_rules_format == "inherit" ? intake_adapter : intake_rules_format
  end

  def option_value(key, on: effective_on)
    if OperatingProfileCatalog::WORKBOOK_DEFAULT_KEYS.include?(key) && inherits_legacy_workbook_defaults?
      return OperatingProfileCatalog.option_value(resolved_options(on: on), key)
    end
    if OperatingProfileCatalog::FOLLOWS_DEFAULT_IDS.include?(key.to_s) && !OperatingProfileCatalog.option_stored?(options, key)
      return PaydayRule.unset_rule_for(company, on: on)
    end
    OperatingProfileCatalog.option_value(options, key)
  end

  def resolved_options(on: effective_on)
    resolved = OperatingProfileCatalog.resolve_options(options)
    OperatingProfileCatalog::FOLLOWS_DEFAULT_IDS.each do |key|
      *path, leaf = key.split(".")
      (path.reduce(resolved) { |node, segment| node[segment] ||= {} })[leaf] = option_value(key, on: on)
    end
    return resolved unless inherits_legacy_workbook_defaults?

    defaults = PayrollIntake::EffectiveSettings.legacy_workbook_defaults(company: company, start_date: on)
    resolved["overtime"]["mode"] = defaults.fetch(:overtime_mode)
    resolved["workweek"]["alignment"] = defaults.fetch(:workweek_alignment)
    resolved
  end

  def inherits_legacy_workbook_defaults?
    options.is_a?(Hash) && options[OperatingProfileCatalog::WORKBOOK_DEFAULTS_MARKER] == true
  end

  def legacy_workbook_baseline?
    inherits_legacy_workbook_defaults? && version == 1 && changed_by_id.nil? &&
      reason == ClientOperatingProfiles::LegacyProfileBuilder::BACKFILL_REASON
  end

  # A version derived from this one keeps its provenance: whether it stays
  # pinned to its legacy resolution, and the settings it explicitly overrides.
  def carried_provenance
    { legacy_pinned: legacy_pinned, explicit_override_keys: Array(explicit_override_keys).dup }
  end

  def serialize_payload(on: effective_on)
    {
      id: id,
      company_id: company_id,
      effective_on: effective_on&.iso8601,
      ends_on: ends_on&.iso8601,
      version: version,
      lock_version: lock_version,
      offering: offering,
      hours_source: hours_source,
      intake_adapter: intake_adapter,
      intake_rules_format: intake_rules_format,
      client_portal_enabled: client_portal_enabled,
      employee_portal_enabled: employee_portal_enabled,
      options: resolved_options(on: on),
      legacy_pinned: legacy_pinned,
      explicit_override_keys: Array(explicit_override_keys),
      changed_by_id: changed_by_id,
      reason: reason,
      confirmed_at: confirmed_at&.utc&.iso8601,
      lifecycle_mode_activated_at: lifecycle_mode_activated_at&.utc&.iso8601,
      lifecycle_mode_activation_failed_at: lifecycle_mode_activation_failed_at&.utc&.iso8601,
      lifecycle_mode_activation_blockers: lifecycle_mode_activation_blockers || {},
      persisted: persisted?,
      created_at: created_at&.utc&.iso8601,
      updated_at: updated_at&.utc&.iso8601
    }
  end

  private

  def normalize_attributes
    self.intake_adapter = nil if intake_adapter.blank?
    if options.nil?
      self.options = {}
    elsif options.is_a?(Hash)
      self.options = options.deep_stringify_keys
    end
    self.lifecycle_mode_activation_blockers = {} if lifecycle_mode_activation_blockers.nil?
    self.explicit_override_keys = [] if explicit_override_keys.nil?
  end

  def ends_on_not_before_effective_on
    return if ends_on.blank? || effective_on.blank? || ends_on >= effective_on

    errors.add(:ends_on, "must be on or after the effective date")
  end

  def intake_adapter_matches_hours_source
    if hours_source == "intake_adapter"
      if intake_adapter.blank?
        errors.add(:intake_adapter, "is required when hours_source is intake_adapter")
      elsif !OperatingProfileCatalog.registered_intake_adapters.include?(intake_adapter)
        errors.add(:intake_adapter, "must be a registered intake adapter")
      end
    elsif intake_adapter.present?
      errors.add(:intake_adapter, "must be blank unless hours_source is intake_adapter")
    end
  end

  def no_overlapping_versions
    return if company_id.blank? || effective_on.blank?
    return if ends_on.present? && ends_on < effective_on

    scope = self.class.where(company_id: company_id)
    scope = scope.where.not(id: id) if persisted?

    overlaps = if ends_on.present?
      scope.where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", ends_on, effective_on)
    else
      scope.where("ends_on IS NULL OR ends_on >= ?", effective_on)
    end

    return unless overlaps.exists?

    errors.add(:base, "Operating profile effective dates overlap an existing version for this company")
  end

  # Bank changes (M4, D3), the client-managed lifecycle mode while locked, and
  # the M5/M6 switches can't move off their locked defaults; the Employee app
  # switch's own parts are gated by their activations instead (CompanyFeatures).
  # Only a save that moves a locked setting away from its locked default fails:
  # a legacy row stored with a non-default value can still be closed (its dates
  # changed) or sanitized, so turning the employee app off always works. Such a
  # setting reads as its locked default anyway (CompanyFeatures::LOCKED_OFF).
  def locked_switches_off
    before = new_record? ? {} : (options_in_database || {})
    CompanyFeatures::LOCKED_OFF.each do |key|
      locked_default = OperatingProfileCatalog.locked_default_for(key)
      next if option_value(key) == locked_default
      next if OperatingProfileCatalog.option_value(before, key) != locked_default

      errors.add(:options, "#{OperatingProfileCatalog.find(key)&.label || key} is locked until its milestone launches")
    end
  end

  def lifecycle_mode_activation_blockers_must_be_hash
    return if lifecycle_mode_activation_blockers.is_a?(Hash)

    errors.add(:lifecycle_mode_activation_blockers, "must be a JSON object")
  end

  def explicit_override_keys_must_name_settings
    keys = explicit_override_keys
    return if keys.is_a?(Array) && keys.uniq.size == keys.size &&
      keys.all? { |key| key.is_a?(String) && OperatingProfileCatalog.find(key) }

    errors.add(:explicit_override_keys, "must list distinct operating profile settings")
  end

  def options_valid_against_catalog
    OperatingProfileCatalog.validate_options(options, intake_adapter: effective_intake_rules_format).each do |message|
      errors.add(:options, message)
    end
  end
end
