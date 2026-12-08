# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Organizations
        # Firm-wide pay-period close-out checklist defaults: core step
        # defaults and custom item templates. Runs under a system tenant
        # scope, so the target organization is checked explicitly: platform
        # admins may manage any organization, organization admins only their own.
        class ChecklistDefaultsController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as!
          before_action :forbid_write_maintenance!, only: %i[update]

          # GET /api/v1/admin/organizations/:organization_id/checklist_defaults
          def show
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            render json: CloseoutChecklists::OrganizationDefaultsService.status_for(organization)
          end

          # PATCH /api/v1/admin/organizations/:organization_id/checklist_defaults
          def update
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            CloseoutChecklists::OrganizationDefaultsService.update!(
              organization,
              actor: current_user,
              core_step_defaults: params.key?(:core_step_defaults) ? params[:core_step_defaults] : :unchanged,
              custom_item_templates: params.key?(:custom_item_templates) ? params[:custom_item_templates] : :unchanged
            )
            render json: CloseoutChecklists::OrganizationDefaultsService.status_for(organization.reload)
          rescue CloseoutChecklists::OrganizationDefaultsService::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue CloseoutChecklists::OrganizationDefaultsService::Invalid, ActiveRecord::RecordInvalid => error
            render json: { error: error.message }, status: :unprocessable_content
          end

          private

          def rls_system_reason
            "Manage organization close-out checklist defaults"
          end

          def forbid_view_as!
            return unless Current.view_as_grant

            render json: {
              error: "Organization checklist defaults cannot be accessed while viewing as another user.",
              code: "view_as_forbidden"
            }, status: :forbidden
          end

          def forbid_write_maintenance!
            render_write_maintenance if WriteMaintenance.enabled?
          end

          def target_organization
            raw_id = params[:organization_id].to_s
            unless raw_id.match?(/\A[1-9]\d{0,18}\z/) && raw_id.to_i <= 2**63 - 1
              render json: { error: "Organization not found" }, status: :not_found
              return
            end

            header = request.headers["X-Organization-Id"].presence
            if header && header.to_s != raw_id
              render json: { error: "You do not have access to this organization" }, status: :forbidden
              return
            end

            unless current_user.super_admin? || raw_id.to_i == current_user.organization_id
              render json: { error: "You do not have access to this organization" }, status: :forbidden
              return
            end

            organization = Organization.find_by(id: raw_id.to_i)
            render json: { error: "Organization not found" }, status: :not_found unless organization
            organization
          end
        end
      end
    end
  end
end
