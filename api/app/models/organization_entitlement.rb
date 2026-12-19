# frozen_string_literal: true

# What an organization (firm) is entitled to: organization modules, capacity
# limits, and whether entitlement gates enforce or only advise. Read through
# PlatformEntitlements.for_organization, never directly.
class OrganizationEntitlement < ApplicationRecord
  include EntitlementVersioning

  LIMIT_KEYS = %w[client_limit staff_seat_limit seasonal_seat_limit custom_domain_limit].freeze
  MAX_CLIENT_LIMIT = 2_147_483_647
  DEFAULT_SEASONAL_SEAT_LIMIT = 0
  DEFAULT_CUSTOM_DOMAIN_LIMIT = 1

  belongs_to :organization

  before_validation :apply_limit_defaults, on: :create

  validate :enabled_module_keys_known
  validate :limits_valid

  # Enabled keys plus implied ones (org.website with Firm Operations or Tax Practice).
  def module_keys
    PlatformModuleCatalog.with_implied(enabled_module_keys)
  end

  def website_entitled?
    module_keys.include?("org.website")
  end

  private

  def apply_limit_defaults
    self.limits = {} if limits.nil?
    return unless limits.is_a?(Hash)

    self.limits = limits.stringify_keys
    return unless enabled_module_keys.is_a?(Array)

    limits["seasonal_seat_limit"] = DEFAULT_SEASONAL_SEAT_LIMIT unless limits.key?("seasonal_seat_limit")
    if website_entitled? && limits["custom_domain_limit"].nil?
      limits["custom_domain_limit"] = DEFAULT_CUSTOM_DOMAIN_LIMIT
    end
  end

  def enabled_module_keys_known
    validate_string_array(:enabled_module_keys, PlatformModuleCatalog::ORGANIZATION_MODULE_KEYS)
  end

  def limits_valid
    unless limits.is_a?(Hash)
      errors.add(:limits, "must be an object")
      return
    end

    unknown = limits.keys - LIMIT_KEYS
    errors.add(:limits, "includes unknown limits: #{unknown.join(', ')}") if unknown.any?
    validate_limit("client_limit", minimum: 1, maximum: MAX_CLIENT_LIMIT, allow_nil: true)
    validate_limit("staff_seat_limit", minimum: 1, allow_nil: true)
    validate_limit("seasonal_seat_limit", minimum: 0, allow_nil: false)
    validate_limit("custom_domain_limit", minimum: 0, allow_nil: true)
  end
end
