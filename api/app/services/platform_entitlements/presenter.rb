# frozen_string_literal: true

module PlatformEntitlements
  # JSON shapes for the entitlement read APIs and the /auth/me summary.
  # Commercial terms (plan tier, payer, limits) appear only in staff views.
  module Presenter
    STAFF_ROLES = StaffRolePolicy::CAPABILITY_ROLES.fetch(:staff_workspace)

    class << self
      def organization(view, on: PayrollBusinessClock.today)
        {
          organization_id: view.organization.id,
          legacy: view.legacy?,
          version: view.version,
          effective_on: view.effective_on&.iso8601,
          enforcement_mode: view.enforcement_mode,
          enabled_module_keys: view.enabled_module_keys,
          module_keys: view.module_keys,
          implied_module_keys: view.module_keys - view.enabled_module_keys,
          limits: view.limits,
          seasonal_seats_active_until: view.seasonal_seats_active_until&.iso8601,
          capacity: Capacity.summary(view, on: on)
        }
      end

      def company(view)
        {
          company_id: view.company.id,
          company_name: view.company.name,
          organization_id: view.company.organization_id,
          legacy: view.legacy?,
          practice_copy: view.practice_copy?,
          demo: view.company.demo?,
          version: view.version,
          effective_on: view.effective_on&.iso8601,
          plan_key: view.plan_key,
          plan_label: PlatformPlanCatalog.label_for(view.plan_key),
          addon_module_keys: view.addon_module_keys,
          payer_type: view.payer_type,
          enforcement_mode: view.enforcement_mode,
          organization_enforcement_mode: view.organization_view.enforcement_mode,
          limits: view.limits,
          module_keys: view.module_keys,
          organization_module_keys: view.organization_view.module_keys
        }
      end

      def managed_company(view)
        {
          id: view.company.id, name: view.company.name, active: view.company.active?,
          live_payroll: view.company.live_payroll?, demo: view.company.demo?, practice_copy: view.practice_copy?,
          legacy: view.legacy?, plan_key: view.plan_key, addon_module_keys: view.addon_module_keys,
          payer_type: view.payer_type, enforcement_mode: view.enforcement_mode
        }
      end

      # Role-scoped summary for /auth/me. user is the viewed user under View-As.
      def auth_summary(user:, company:)
        return unless user

        return if user.tax_client?

        organization = company&.organization || user.organization
        return unless organization

        organization_view = PlatformEntitlements.for_organization(organization)
        return { organization_modules: organization_view.module_keys } if user.tax_only?

        company_view = PlatformEntitlements.for_company(company, organization_view: organization_view) if company
        unless STAFF_ROLES.include?(user.role)
          return { company_modules: company_view&.module_keys, enforcement_mode: company_view&.enforcement_mode }
        end

        {
          organization_id: organization.id,
          organization_modules: organization_view.module_keys,
          organization_enforcement_mode: organization_view.enforcement_mode,
          organization_legacy: organization_view.legacy?,
          company_id: company&.id,
          company_plan: company_view&.plan_key,
          company_addons: company_view&.addon_module_keys,
          company_modules: company_view&.module_keys,
          company_legacy: company_view&.legacy?,
          payer_type: company_view&.payer_type,
          enforcement_mode: company_view&.enforcement_mode,
          limits_summary: Capacity.summary(organization_view)
        }
      end
    end
  end
end
