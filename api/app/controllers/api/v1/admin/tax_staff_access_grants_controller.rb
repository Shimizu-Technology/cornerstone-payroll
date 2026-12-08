# frozen_string_literal: true

module Api
  module V1
    module Admin
      class TaxStaffAccessGrantsController < BaseController
        include InvitationDeliveryOutcome
        include RecentVerification
        include StaffSeatLimitHandling
        include TaxStaffInviteWorkflow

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

        rescue_from OrganizationModuleSwitchService::Forbidden do |error|
          render json: { error: error.message, code: "organization_forbidden" }, status: :forbidden
        end

        rescue_from OrganizationModuleSwitchService::ModuleNotEntitled do |error|
          render json: {
            error: error.message,
            code: "module_not_entitled",
            module_key: error.module_key,
            switch_key: error.switch_key
          }, status: :forbidden
        end

        rescue_from OrganizationModuleSwitchService::StepUpRequired do
          render_shared_login_second_factor_required
        end

        rescue_from OrganizationModuleSwitchService::Invalid do |error|
          render json: { error: error.message, code: "invalid_setting_value" }, status: :unprocessable_content
        end

        rescue_from OrganizationModuleSwitchService::NotReady do |error|
          render json: {
            error: error.message,
            code: "organization_module_not_ready",
            failing_checks: error.failures.map(&:as_json)
          }, status: :unprocessable_content
        end

        rescue_from OrganizationModuleSwitchService::Conflict do |error|
          render json: { error: error.message, code: "switch_conflict" }, status: :conflict
        end

        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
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
          outcome = perform_tax_only_invitation!(
            organization_id: organization.id,
            email: permitted[:email],
            name: permitted[:name],
            tax_role: permitted[:tax_role],
            tax_user_id: permitted[:tax_user_id],
            metadata: permitted[:metadata]
          )
          return unless outcome

          result, invitation_delivery = outcome
          user = result.user.reload
          grant = TaxStaffAccessGrant.includes(:user, :granted_by, :revoked_by).find(result.grant.id)
          payload = {
            data: grant_json(grant),
            user: invited_user_json(user),
            **invitation_delivery
          }
          payload[:warnings] = result.warnings if result.warnings.any?
          render json: payload, status: :created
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
            metadata: permitted.key?(:metadata) ? (permitted[:metadata]&.to_h || {}) : :unset,
            expected_updated_at: permitted.key?(:expected_updated_at) ? permitted[:expected_updated_at] : :unset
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
          expected_id = parse_optional_expected_id
          reason = if params.key?(:reason)
            params[:reason]
          elsif params[:settings].is_a?(ActionController::Parameters) && params[:settings].key?(:reason)
            params.dig(:settings, :reason)
          end

          updated_org = grant_service.update_shared_login_setting!(
            organization_id: organization.id,
            enabled: enabled,
            reason: reason,
            expected_id: expected_id,
            session_claims: @clerk_token_payload
          )
          open_switch_id = OrganizationModuleSwitch
            .for_organization(updated_org)
            .for_key(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY)
            .open
            .pick(:id)

          render json: {
            data: {
              organization_id: updated_org.id,
              tax_staff_shared_login_enabled: updated_org.tax_staff_shared_login_enabled?,
              open_switch_id: open_switch_id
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
          param_id = params[:organization_id].presence ||
            params.dig(:tax_staff_access_grant, :organization_id).presence ||
            params.dig(:settings, :organization_id).presence
          header_id = request.headers["X-Organization-Id"].presence

          if param_id && header_id && param_id.to_s != header_id.to_s
            render json: { error: "You do not have access to this organization" }, status: :forbidden
            return nil
          end

          raw_id = param_id || header_id

          if raw_id.blank?
            return current_user.organization
          end

          unless raw_id.to_s.match?(/\A[1-9]\d{0,18}\z/) && raw_id.to_i <= 2**63 - 1
            render json: { error: "Invalid organization_id" }, status: :unprocessable_content
            return nil
          end

          unless current_user.super_admin? || raw_id.to_i == current_user.organization_id
            render json: { error: "You do not have access to this organization" }, status: :forbidden
            return nil
          end

          organization = Organization.find_by(id: raw_id.to_i)
          unless organization
            render json: { error: "Organization not found" }, status: :not_found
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
          source.permit(:tax_role, :tax_user_id, :expected_updated_at, metadata: {})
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

        def parse_optional_expected_id
          settings = params[:settings]
          has_key = params.key?(:expected_id) || (settings.is_a?(ActionController::Parameters) && settings.key?(:expected_id))
          return :unset unless has_key

          raw = params.key?(:expected_id) ? params[:expected_id] : settings[:expected_id]
          return nil if raw.nil? || raw == ""
          return raw if raw.is_a?(Integer) && raw.positive?
          return raw.to_i if raw.is_a?(String) && raw.match?(/\A[1-9]\d{0,18}\z/) && raw.to_i <= 2**63 - 1

          raise TaxStaffAccess::GrantService::Error.new(
            "expected_id must be a positive integer or null",
            code: "invalid_setting_value",
            status: :unprocessable_content
          )
        end

        def render_shared_login_second_factor_required
          label = OrganizationModuleSwitchService.label_for(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY)
          if impersonated_session?
            render json: { error: "Exit Sign in as before turning on #{label}." }, status: :forbidden
          elsif !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
            render_enrollment_required(message: "Set up two-step sign-in on your own account before turning on #{label}.")
          else
            render_reverification_required(level: "second_factor")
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
            updated_at: grant.updated_at&.iso8601(6)
          }
        end
      end
    end
  end
end
