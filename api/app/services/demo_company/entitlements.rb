# frozen_string_literal: true

module DemoCompany
  # Demo setup never bypasses entitlements. Inside an enforced organization, a
  # demo company gets a plan covering every demo scenario (the client portal,
  # the employee app, HR switches and timekeeping) through the shared
  # InitialAssigner before any switch or portal turns on. A plan that already
  # covers them is kept; add-ons, payer and limits carry over. Demo companies
  # in an advisory organization are left as they are.
  module Entitlements
    PLAN_KEY = "workforce_suite"
    REASON = "Demo company setup: assign the demo plan"

    def self.ensure!(company, actor:)
      organization_view = PlatformEntitlements.for_organization(company.organization)
      return unless organization_view.enforced?

      view = PlatformEntitlements.for_company(company, organization_view: organization_view)
      return view.record if view.assigned? && (PlatformPlanCatalog.module_keys_for(PLAN_KEY) - view.module_keys).empty?

      PlatformEntitlements::InitialAssigner.new(actor: actor, reason: REASON).assign_company!(
        company: company, plan_key: PLAN_KEY, enforcement_mode: view.record&.enforcement_mode || organization_view.enforcement_mode,
        addon_module_keys: view.addon_module_keys, payer_type: view.payer_type || "firm", limits: view.limits
      )
    end
  end
end
