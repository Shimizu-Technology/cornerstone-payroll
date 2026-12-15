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

    # Organization FOR SHARE then Company FOR UPDATE, like the entitlement
    # writers, held from the read through the assignment so the carried-over
    # add-ons, payer, limits and mode can't go stale. Create already holds
    # Organization FOR UPDATE, which satisfies FOR SHARE. addon_module_keys
    # adds company add-ons a dedicated demo needs (MultiYearHistory: Register
    # Import) to the ones carried over.
    def self.ensure!(company, actor:, addon_module_keys: [])
      system_scope do
        ApplicationRecord.transaction do
          OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
          locked = Company.lock("FOR UPDATE").find(company.id)
          organization_view, view = ActiveRecord::Base.uncached do
            organization_view = PlatformEntitlements.for_organization(locked.organization)
            [ organization_view, PlatformEntitlements.for_company(locked, organization_view: organization_view) ]
          end
          next unless organization_view.enforced?
          required = PlatformPlanCatalog.module_keys_for(PLAN_KEY) + Array(addon_module_keys)
          next view.record if view.assigned? && (required - view.module_keys).empty?

          PlatformEntitlements::InitialAssigner.new(actor: actor, reason: REASON).assign_company!(
            company: locked, plan_key: PLAN_KEY, enforcement_mode: view.record&.enforcement_mode || organization_view.enforcement_mode,
            addon_module_keys: (view.addon_module_keys | Array(addon_module_keys)), payer_type: view.payer_type || "firm", limits: view.limits
          )
        end
      end
    end

    def self.system_scope(&)
      TenantScope.current ? yield : TenantScope.as_system(reason: REASON, &)
    end
    private_class_method :system_scope
  end
end
