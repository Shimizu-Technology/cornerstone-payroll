# frozen_string_literal: true

# Named employer plan tiers and the add-ons a company or organization may
# hold on top of them. Independent of ClientOperatingProfile#offering: a plan
# never rewrites a profile's offering, and an offering never implies a plan.
# Commercial terms stay out of this repository: no prices.
module PlatformPlanCatalog
  VERSION = 1

  PLANS = {
    "base" => { label: "Base", module_keys: %w[core.payroll] },
    "portals_hr" => { label: "Portals & HR", module_keys: %w[core.payroll company.portals_and_hr] },
    "workforce_suite" => { label: "Workforce Suite", module_keys: %w[core.payroll company.portals_and_hr company.timekeeping] }
  }.transform_values(&:freeze).freeze

  PLAN_KEYS = PLANS.keys.freeze
  DEFAULT_PLAN_KEY = "base"

  COMPANY_ADDON_KEYS = %w[company.register_import company.certified_payroll company.website].freeze
  ORGANIZATION_ADDON_KEYS = %w[org.firm_ops org.tax_practice org.website].freeze

  class << self
    def module_keys_for(plan_key)
      PLANS.fetch(plan_key).fetch(:module_keys)
    end

    def label_for(plan_key)
      PLANS.dig(plan_key, :label)
    end

    def as_json_catalog
      {
        version: VERSION,
        plans: PLANS.map { |key, plan| { key: key, label: plan[:label], module_keys: plan[:module_keys] } },
        default_plan_key: DEFAULT_PLAN_KEY,
        company_addons: COMPANY_ADDON_KEYS.map { |key| { key: key, label: PlatformModuleCatalog.module_definition(key)[:label] } },
        organization_addons: ORGANIZATION_ADDON_KEYS.map do |key|
          { key: key, label: PlatformModuleCatalog.module_definition(key)[:label] }
        end
      }
    end
  end
end
