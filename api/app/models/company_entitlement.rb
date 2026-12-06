# frozen_string_literal: true

# What a company (employer) is entitled to: its plan tier, add-ons, who pays,
# and whether entitlement gates enforce or only advise. Read through
# PlatformEntitlements.for_company, never directly. Practice copies never
# hold a row; demo companies may.
class CompanyEntitlement < ApplicationRecord
  include EntitlementVersioning

  PAYER_TYPES = %w[firm client].freeze
  LIMIT_KEYS = %w[custom_domain_limit].freeze
  DEFAULT_CUSTOM_DOMAIN_LIMIT = 1
  PRACTICE_COPY_ERROR = "Practice copies can't hold entitlements"

  belongs_to :company
  belongs_to :organization

  before_validation :apply_limit_defaults, on: :create

  validates :plan_key, inclusion: { in: PlatformPlanCatalog::PLAN_KEYS }
  validates :payer_type, inclusion: { in: PAYER_TYPES }
  validate :addon_module_keys_known
  validate :limits_valid
  validate :company_eligible, on: :create

  def module_keys
    return [] unless PlatformPlanCatalog::PLANS.key?(plan_key)

    PlatformPlanCatalog.module_keys_for(plan_key) | Array(addon_module_keys)
  end

  def website_entitled?
    Array(addon_module_keys).include?("company.website")
  end

  private

  def apply_limit_defaults
    self.limits = {} if limits.nil?
    return unless limits.is_a?(Hash)

    self.limits = limits.stringify_keys
    return unless addon_module_keys.is_a?(Array)

    limits["custom_domain_limit"] = DEFAULT_CUSTOM_DOMAIN_LIMIT if website_entitled? && limits["custom_domain_limit"].nil?
  end

  def addon_module_keys_known
    validate_string_array(:addon_module_keys, PlatformPlanCatalog::COMPANY_ADDON_KEYS)
  end

  def limits_valid
    unless limits.is_a?(Hash)
      errors.add(:limits, "must be an object")
      return
    end

    unknown = limits.keys - LIMIT_KEYS
    errors.add(:limits, "includes unknown limits: #{unknown.join(', ')}") if unknown.any?
    validate_limit("custom_domain_limit", minimum: 0, allow_nil: true)
  end

  def company_eligible
    return unless company

    errors.add(:company, PRACTICE_COPY_ERROR) if company.practice_copy?
    errors.add(:organization, "must be the company's organization") if organization_id != company.organization_id
  end
end
