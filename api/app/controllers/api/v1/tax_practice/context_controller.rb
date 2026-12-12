# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The signed-in staff member's Tax Practice context (#970): every Tax
      # staff role may read show; admin is the admin-only probe the Tax admin
      # routes share.
      class ContextController < BaseController
        TAX_MODULE_KEY = "org.tax_practice"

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

        # Whether each Tax switch is on with org.tax_practice entitled, read
        # once per request through organization_module_runtime_state (as
        # PortalAccessController does), since the Tax staff scope can't read
        # the switch rows.
        def switches_active
          sql = ActiveRecord::Base.sanitize_sql_array([
            "SELECT ? = ANY (active_switch_keys) AND ? = ANY (entitled_module_keys), " \
            "? = ANY (active_switch_keys) AND ? = ANY (entitled_module_keys) " \
            "FROM organization_module_runtime_state(?)",
            OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY, TAX_MODULE_KEY,
            OrganizationModuleSwitch::TAX_PRACTICE_PUBLIC_INTAKE_KEY, TAX_MODULE_KEY, tax_organization.id
          ])
          portal, intake = ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_rows(sql) }.first
          cast = ActiveModel::Type::Boolean.new
          { client_portal: cast.cast(portal) == true, public_intake: cast.cast(intake) == true }
        end

        def context_payload
          active = switches_active
          {
            organization_id: tax_organization.id,
            organization_name: tax_organization.name,
            demo: tax_organization.demo?,
            user_id: current_user.id,
            grant_id: current_tax_grant.id,
            tax_role: current_tax_grant.tax_role,
            # Whether the Tax Client Portal is on, so Staff Portal Access stays
            # dark until it is (#990).
            client_portal_active: active[:client_portal],
            # Whether Public Personal Tax Intake is on, so the Intake Match
            # Review queue stays dark until it is (#991).
            public_intake_active: active[:public_intake]
          }
        end
      end
    end
  end
end
