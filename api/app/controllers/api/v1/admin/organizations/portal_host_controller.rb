# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Organizations
        # Dedicated endpoint to read and configure organizations.portal_host_label
        # before org.tax_practice.client_portal is activated (#982). Runs under a
        # system tenant scope and checks the target organization explicitly:
        # platform admins may manage any organization, organization admins only
        # their own.
        class PortalHostController < BaseController
          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as!
          before_action :forbid_write_maintenance!, only: %i[update]

          # GET /api/v1/admin/organizations/:organization_id/portal_host
          def show
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            render json: OrganizationPortalHostService.status_for(organization)
          end

          # PATCH /api/v1/admin/organizations/:organization_id/portal_host
          def update
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            unless params.key?(:portal_host_label)
              return render json: { error: "Supply portal_host_label" }, status: :unprocessable_content
            end

            updated = OrganizationPortalHostService.update!(
              organization,
              portal_host_label: params[:portal_host_label],
              actor: current_user
            )

            render json: OrganizationPortalHostService.status_for(updated)
          rescue OrganizationPortalHostService::Locked => error
            render json: { error: error.message, code: "portal_host_label_locked" }, status: :unprocessable_content
          rescue OrganizationPortalHostService::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue OrganizationPortalHostService::Invalid, ActiveRecord::RecordInvalid => error
            render json: { error: error.message }, status: :unprocessable_content
          end

          private

          def rls_system_reason
            "Manage organization Tax Client Portal host label"
          end

          def forbid_view_as!
            return unless Current.view_as_grant

            render json: {
              error: "Organization portal host settings cannot be accessed while viewing as another user.",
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
            unless organization
              render json: { error: "Organization not found" }, status: :not_found
              return
            end

            organization
          end
        end
      end
    end
  end
end
