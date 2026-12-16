# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Organizations
        # Organization-scoped operational module switches (org.firm_ops.enabled,
        # org.tax_staff_shared_login). Runs under a system tenant scope, so the
        # target organization is checked explicitly: platform admins may manage
        # any organization, organization admins only their own.
        class ModuleSwitchesController < BaseController
          include RecentVerification

          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as!
          before_action :forbid_write_maintenance!, only: %i[update]

          # GET /api/v1/admin/organizations/:organization_id/module_switches
          def index
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            render json: OrganizationModuleSwitchService.status_for(organization)
          end

          # PATCH /api/v1/admin/organizations/:organization_id/module_switches/:key
          def update
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            on = parse_strict_boolean!(params[:on])
            expected_id = parse_required_expected_id!
            key = params[:key].to_s

            if on
              checks = params[:checks]
              checks = checks.to_unsafe_h if checks.is_a?(ActionController::Parameters)
              OrganizationModuleSwitchService.turn_on!(
                organization,
                key,
                actor: current_user,
                expected_id: expected_id,
                checks: checks || {},
                reason: params[:reason],
                session_claims: @clerk_token_payload
              )
            else
              OrganizationModuleSwitchService.turn_off!(
                organization,
                key,
                actor: current_user,
                expected_id: expected_id,
                reason: params[:reason]
              )
            end

            status_payload = OrganizationModuleSwitchService.status_for(organization.reload)
            updated_switch = status_payload.fetch(:module_switches).find { |item| item[:key] == key }
            render json: status_payload.merge(module_switch: updated_switch)
          rescue OrganizationModuleSwitchService::ModuleNotEntitled => error
            render json: {
              error: error.message,
              code: "module_not_entitled",
              module_key: error.module_key,
              switch_key: error.switch_key
            }, status: :forbidden
          rescue OrganizationModuleSwitchService::StepUpRequired
            render_second_factor_required(params[:key].to_s)
          rescue OrganizationModuleSwitchService::NotReady => error
            render json: {
              error: error.message,
              code: "organization_module_not_ready",
              failing_checks: error.failures.map(&:as_json)
            }, status: :unprocessable_content
          rescue OrganizationModuleSwitchService::Conflict => error
            render json: { error: error.message, code: "switch_conflict" }, status: :conflict
          rescue OrganizationModuleSwitchService::Forbidden => error
            render json: { error: error.message }, status: :forbidden
          rescue OrganizationModuleSwitchService::Invalid, ActiveRecord::RecordInvalid => error
            render json: { error: error.message }, status: :unprocessable_content
          end

          private

          def rls_system_reason
            "Manage organization operational module switches"
          end

          def forbid_view_as!
            return unless Current.view_as_grant

            render json: {
              error: "Organization module switches cannot be accessed while viewing as another user.",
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

          def parse_strict_boolean!(value)
            case value
            when true, "true" then true
            when false, "false" then false
            else
              raise OrganizationModuleSwitchService::Invalid, "Supply the requested state and the current open switch ID"
            end
          end

          def parse_required_expected_id!
            unless params.key?(:expected_id)
              raise OrganizationModuleSwitchService::Invalid, "Supply the requested state and the current open switch ID"
            end

            raw = params[:expected_id]
            return nil if raw.nil? || raw == ""
            return raw if raw.is_a?(Integer) && raw.positive?
            return raw.to_i if raw.is_a?(String) && raw.match?(/\A[1-9]\d{0,18}\z/) && raw.to_i <= 2**63 - 1

            raise OrganizationModuleSwitchService::Invalid, "Supply the requested state and the current open switch ID"
          end

          # Always a second factor, whatever REQUIRE_MFA says.
          def render_second_factor_required(key)
            label = OrganizationModuleSwitchService.label_for(key)
            if impersonated_session?
              render json: { error: "Exit Sign in as before turning on #{label}." }, status: :forbidden
            elsif !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
              render_enrollment_required(message: "Set up two-step sign-in on your own account before turning on #{label}.")
            else
              render_reverification_required(level: "second_factor")
            end
          end
        end
      end
    end
  end
end
