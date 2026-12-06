# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TaxStaffAccessGrantsController < BaseController
        before_action :forbid_view_as!
        before_action :forbid_write_maintenance!, only: %i[create update revoke]

        # GET /api/v1/admin/tax_staff_access_grants
        def index
          organization = resolve_target_organization
          return unless organization

          grants = TaxStaffAccessGrant
            .for_organization(organization.id)
            .includes(:user, :granted_by, :revoked_by)
            .order(created_at: :desc, id: :desc)
          grants = grants.where(status: params[:status].to_s) if TaxStaffAccessGrant::STATUSES.include?(params[:status].to_s)
          grants = grants.where(user_id: params[:user_id].to_i) if params[:user_id].to_s.match?(/\A[1-9]\d*\z/)

          render json: {
            data: grants.map { |grant| grant_json(grant) },
            organization_id: organization.id,
            tax_staff_shared_login_enabled: organization.tax_staff_shared_login_enabled?
          }
        end

        # POST /api/v1/admin/tax_staff_access_grants
        def create
          organization = resolve_target_organization
          return unless organization

          permitted = create_params
          grant = grant_service.grant!(
            organization_id: organization.id,
            user_id: permitted.fetch(:user_id),
            tax_role: permitted.fetch(:tax_role),
            tax_user_id: permitted[:tax_user_id].presence,
            metadata: permitted[:metadata]&.to_h || {}
          )

          render json: { data: grant_json(grant) }, status: :created
        rescue KeyError, ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_content
        rescue ActiveRecord::RecordNotFound => e
          render json: { error: e.message }, status: :not_found
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_content
        rescue TaxStaffAccess::GrantService::Error => e
          render json: { error: e.message, code: e.code }, status: e.status
        end

        # PATCH/PUT /api/v1/admin/tax_staff_access_grants/:id
        def update
          organization = resolve_target_organization
          return unless organization

          permitted = update_params
          grant = grant_service.update!(
            grant_id: params[:id],
            organization_id: organization.id,
            tax_role: permitted.key?(:tax_role) ? permitted[:tax_role] : :unset,
            tax_user_id: permitted.key?(:tax_user_id) ? permitted[:tax_user_id].presence : :unset,
            metadata: permitted.key?(:metadata) ? (permitted[:metadata]&.to_h || {}) : :unset
          )

          render json: { data: grant_json(grant) }
        rescue ActiveRecord::RecordNotFound => e
          render json: { error: e.message }, status: :not_found
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_content
        rescue TaxStaffAccess::GrantService::Error => e
          render json: { error: e.message, code: e.code }, status: e.status
        end

        # POST /api/v1/admin/tax_staff_access_grants/:id/revoke
        def revoke
          organization = resolve_target_organization
          return unless organization

          grant = grant_service.revoke!(
            grant_id: params[:id],
            organization_id: organization.id,
            reason: params[:revocation_reason].presence || params.dig(:tax_staff_access_grant, :revocation_reason).presence
          )

          render json: { data: grant_json(grant) }
        rescue ActiveRecord::RecordNotFound => e
          render json: { error: e.message }, status: :not_found
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages }, status: :unprocessable_content
        rescue TaxStaffAccess::GrantService::Error => e
          render json: { error: e.message, code: e.code }, status: e.status
        end

        private

        def rls_system_reason
          "Manage organization Tax staff access grants"
        end

        def forbid_view_as!
          return unless Current.view_as_grant

          render json: { error: "Tax staff access grants cannot be managed while viewing as another user.", code: "view_as_forbidden" },
            status: :forbidden
        end

        def forbid_write_maintenance!
          render_write_maintenance if WriteMaintenance.enabled?
        end

        def resolve_target_organization
          raw_id = params[:organization_id].presence ||
            params.dig(:tax_staff_access_grant, :organization_id).presence ||
            request.headers["X-Organization-Id"].presence

          if raw_id.blank?
            return current_user.organization
          end

          unless raw_id.to_s.match?(/\A[1-9]\d*\z/)
            render json: { error: "Invalid organization_id" }, status: :unprocessable_content
            return nil
          end

          organization = Organization.find_by(id: raw_id.to_i)
          unless organization
            render json: { error: "Organization not found" }, status: :not_found
            return nil
          end

          unless current_user.super_admin? || organization.id == current_user.organization_id
            render json: { error: "You do not have access to this organization" }, status: :forbidden
            return nil
          end

          organization
        end

        def grant_service
          TaxStaffAccess::GrantService.new(actor: current_user)
        end

        def create_params
          source = params[:tax_staff_access_grant].is_a?(ActionController::Parameters) ? params.require(:tax_staff_access_grant) : params
          source.permit(:user_id, :tax_role, :tax_user_id, metadata: {})
        end

        def update_params
          source = params[:tax_staff_access_grant].is_a?(ActionController::Parameters) ? params.require(:tax_staff_access_grant) : params
          source.permit(:tax_role, :tax_user_id, metadata: {})
        end

        def grant_json(grant)
          {
            id: grant.id,
            organization_id: grant.organization_id,
            user_id: grant.user_id,
            user_email: grant.user&.email,
            user_name: grant.user&.name,
            user_role: grant.user&.role,
            user_active: grant.user&.active,
            tax_role: grant.tax_role,
            tax_user_id: grant.tax_user_id,
            status: grant.status,
            granted_by_id: grant.granted_by_id,
            granted_at: grant.granted_at&.iso8601,
            revoked_by_id: grant.revoked_by_id,
            revoked_at: grant.revoked_at&.iso8601,
            revocation_reason: grant.revocation_reason,
            metadata: grant.metadata,
            created_at: grant.created_at&.iso8601,
            updated_at: grant.updated_at&.iso8601
          }
        end
      end
    end
  end
end
