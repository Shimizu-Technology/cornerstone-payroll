# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The signed-in staff member's Tax Practice context (#970): every Tax
      # staff role may read show; admin is the admin-only probe the Tax admin
      # routes share.
      class ContextController < BaseController
        before_action :require_tax_admin!, only: :admin

        # GET /api/v1/tax_practice/context
        def show
          tax_audit("read")
          render json: context_payload
        end

        # GET /api/v1/tax_practice/admin_context
        def admin
          tax_audit("read")
          render json: context_payload
        end

        private

        # Read through organization_module_runtime_state, as PortalAccessController
        # does, since the Tax staff scope can't read the switch rows.
        def switch_active?(key)
          sql = ActiveRecord::Base.sanitize_sql_array([
            "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)", key, tax_organization.id
          ])
          ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
        end

        def context_payload
          {
            organization_id: tax_organization.id,
            organization_name: tax_organization.name,
            demo: tax_organization.demo?,
            user_id: current_user.id,
            grant_id: current_tax_grant.id,
            tax_role: current_tax_grant.tax_role,
            # Whether the Tax Client Portal is on, so Staff Portal Access stays
            # dark until it is (#990).
            client_portal_active: switch_active?(OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY),
            # Whether Public Personal Tax Intake is on, so the Intake Match
            # Review queue stays dark until it is (#991).
            public_intake_active: switch_active?(OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY)
          }
        end
      end
    end
  end
end
