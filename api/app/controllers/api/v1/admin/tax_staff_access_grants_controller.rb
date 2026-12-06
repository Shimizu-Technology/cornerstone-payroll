# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TaxStaffAccessGrantsController < BaseController
        include InvitationDeliveryOutcome
        include RecentVerification

        rescue_from KeyError, ActionController::ParameterMissing do |error|
          render json: { error: error.message }, status: :unprocessable_content
        end

        rescue_from ActiveRecord::RecordNotFound do |error|
          render json: { error: error.message }, status: :not_found
        end

        rescue_from ActiveRecord::RecordInvalid do |error|
          render json: { error: error.record.errors.full_messages }, status: :unprocessable_content
        end

        rescue_from TaxStaffAccess::GrantService::Error do |error|
          render json: { error: error.message, code: error.code }, status: error.status
        end

        before_action :forbid_view_as!
        before_action :forbid_write_maintenance!, only: %i[create invite update revoke update_settings]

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
        end

        # POST /api/v1/admin/tax_staff_access_grants/invite
        def invite
          organization = resolve_target_organization
          return unless organization

          permitted = invite_params
          result = grant_service.invite_tax_only!(
            organization_id: organization.id,
            email: permitted[:email],
            name: permitted[:name],
            tax_role: permitted[:tax_role],
            tax_user_id: permitted[:tax_user_id].presence,
            metadata: permitted[:metadata]&.to_h || {}
          )
          skip_default_audit_log!

          clerk_result = create_clerk_invitation(result.user)
          invitation_delivery = invitation_delivery_response(result.user, clerk_result)

          user = result.user.reload
          grant = TaxStaffAccessGrant.includes(:user, :granted_by, :revoked_by).find(result.grant.id)
          render json: {
            data: grant_json(grant),
            user: invited_user_json(user),
            **invitation_delivery
          }, status: :created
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
        end

        # PATCH /api/v1/admin/tax_staff_access_grants/settings
        def update_settings
          skip_default_audit_log!
          organization = resolve_target_organization
          return unless organization

          raw_enabled = if params.key?(:tax_staff_shared_login_enabled)
            params[:tax_staff_shared_login_enabled]
          else
            params.dig(:settings, :tax_staff_shared_login_enabled)
          end
          enabled = parse_strict_boolean(raw_enabled)

          if enabled
            require_direct_recent_verification!(
              impersonation_error: "Exit Sign in as before changing Tax staff shared login settings."
            )
            return if performed?
          end

          updated_org = grant_service.update_shared_login_setting!(
            organization_id: organization.id,
            enabled: enabled,
            reason: params[:reason].presence || params.dig(:settings, :reason).presence
          )

          render json: {
            data: {
              organization_id: updated_org.id,
              tax_staff_shared_login_enabled: updated_org.tax_staff_shared_login_enabled?
            }
          }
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
            params.dig(:settings, :organization_id).presence ||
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

        def invite_params
          source = params[:tax_staff_access_grant].is_a?(ActionController::Parameters) ? params.require(:tax_staff_access_grant) : params
          source.permit(:email, :name, :tax_role, :tax_user_id, metadata: {})
        end

        def update_params
          source = params[:tax_staff_access_grant].is_a?(ActionController::Parameters) ? params.require(:tax_staff_access_grant) : params
          source.permit(:tax_role, :tax_user_id, metadata: {})
        end

        def create_clerk_invitation(user, ignore_existing: false)
          PayrollInvitation.new.send_invite(user, redirect_url: invitation_redirect_url, actor: current_user, ignore_existing: ignore_existing)
        end

        def invited_user_json(user)
          {
            id: user.id,
            email: user.email,
            name: user.name,
            role: user.role,
            organization_id: user.organization_id,
            active: user.active,
            invitation_status: user.invitation_status,
            invitation_pending: user.invitation_pending?,
            invite_email_status: user.invite_email_status,
            invite_email_status_at: user.invite_email_status_at,
            invited_at: user.invited_at&.iso8601
          }
        end

        def parse_strict_boolean(value)
          case value
          when true, "true" then true
          when false, "false" then false
          else
            raise TaxStaffAccess::GrantService::Error.new(
              "tax_staff_shared_login_enabled must be true or false",
              code: "invalid_setting_value",
              status: :unprocessable_content
            )
          end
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
