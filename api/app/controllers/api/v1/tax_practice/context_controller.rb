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

        def context_payload
          {
            organization_id: tax_organization.id,
            organization_name: tax_organization.name,
            demo: tax_organization.demo?,
            user_id: current_user.id,
            grant_id: current_tax_grant.id,
            tax_role: current_tax_grant.tax_role
          }
        end
      end
    end
  end
end
