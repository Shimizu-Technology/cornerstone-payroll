# frozen_string_literal: true

module Api
  module V1
    module Admin
      module Organizations
        # Platform-admin compliance clearances for one organization (#970),
        # such as the tax_practice_counsel record the org.tax_practice.*
        # switches need on a non-demo organization. Platform admins only
        # (:manage_platform); grants and revokes also need the admin's own
        # fresh second factor, whatever REQUIRE_MFA says. Runs under a system
        # tenant scope.
        class ComplianceClearancesController < BaseController
          include RecentVerification

          prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
          before_action :forbid_view_as!
          before_action :forbid_write_maintenance!, only: %i[create revoke]

          # GET /api/v1/admin/organizations/:organization_id/compliance_clearances
          def index
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            clearances = OrganizationComplianceClearance.where(organization_id: organization.id).order(id: :desc).to_a
            user_ids = clearances.flat_map { |row| [ row.granted_by_id, row.revoked_by_id ] }.compact.uniq
            names = User.where(id: user_ids).pluck(:id, :name).to_h
            render json: {
              organization_id: organization.id,
              organization_name: organization.name,
              demo: organization.demo?,
              data: clearances.map { |clearance| OrganizationComplianceClearanceService.as_json_for(clearance, names) }
            }
          end

          # POST /api/v1/admin/organizations/:organization_id/compliance_clearances
          def create
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            clearance = OrganizationComplianceClearanceService.grant!(
              organization,
              kind: params[:kind],
              actor: current_user,
              reason: params[:reason],
              reference_note: params[:reference_note],
              session_claims: @clerk_token_payload
            )
            render json: { data: OrganizationComplianceClearanceService.as_json_for(clearance) }, status: :created
          rescue OrganizationComplianceClearanceService::Error, ActiveRecord::RecordInvalid => error
            render_clearance_error(error)
          end

          # POST /api/v1/admin/organizations/:organization_id/compliance_clearances/:id/revoke
          def revoke
            skip_default_audit_log!
            organization = target_organization
            return unless organization

            clearance = OrganizationComplianceClearanceService.revoke!(
              organization,
              clearance_id: params[:id].to_s.match?(/\A[1-9]\d{0,18}\z/) ? params[:id].to_i : nil,
              actor: current_user,
              reason: params[:revoke_reason].presence || params[:reason],
              session_claims: @clerk_token_payload
            )
            render json: { data: OrganizationComplianceClearanceService.as_json_for(clearance) }
          rescue ActiveRecord::RecordNotFound => error
            render json: { error: error.message }, status: :not_found
          rescue OrganizationComplianceClearanceService::Error, ActiveRecord::RecordInvalid => error
            render_clearance_error(error)
          end

          private

          def rls_system_reason
            "Manage organization compliance clearances"
          end

          def render_clearance_error(error)
            case error
            when OrganizationComplianceClearanceService::StepUpRequired
              if impersonated_session?
                render json: { error: "Exit Sign in as before changing compliance clearances." }, status: :forbidden
              elsif !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
                render_enrollment_required(message: "Set up two-step sign-in on your own account before changing compliance clearances.")
              else
                render_reverification_required(level: "second_factor")
              end
            when OrganizationComplianceClearanceService::Forbidden
              render json: { error: error.message }, status: :forbidden
            when OrganizationComplianceClearanceService::Conflict
              render json: { error: error.message, code: "compliance_clearance_conflict" }, status: :conflict
            when ActiveRecord::RecordInvalid
              render json: { error: error.record.errors.full_messages.join(", ") }, status: :unprocessable_content
            else
              render json: { error: error.message }, status: :unprocessable_content
            end
          end

          def forbid_view_as!
            return unless Current.view_as_grant

            render json: {
              error: "Compliance clearances cannot be accessed while viewing as another user.",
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

            organization = Organization.find_by(id: raw_id.to_i)
            render json: { error: "Organization not found" }, status: :not_found unless organization
            organization
          end
        end
      end
    end
  end
end
