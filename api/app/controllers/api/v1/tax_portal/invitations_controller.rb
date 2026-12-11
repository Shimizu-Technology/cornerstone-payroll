# frozen_string_literal: true

module Api
  module V1
    module TaxPortal
      # Redeems a single-use Tax Client Portal invitation token (#983).
      # Mandatory MFA, View-As refusal, staging binding, WriteMaintenance, and
      # session fencing all run in TaxPortal::BaseController before #redeem.
      class InvitationsController < BaseController
        def redeem
          result = ::TaxPortal::InviteRedemptionService.new(
            token: params[:token],
            clerk_user_id: clerk_user_id,
            current_user: current_user,
            token_payload: @clerk_token_payload,
            request: request,
            portal_origin_organization_id: portal_origin_organization_id
          ).call

          if result.ok?
            render json: result.payload, status: result.status
          else
            record_tax_audit!(
              "security",
              action: "tax_portal_invitations#redeem",
              outcome: "denied",
              http_status: Rack::Utils.status_code(result.status),
              organization_id: result.organization_id || tax_audit_organization_id,
              tax_client_id: result.tax_client_id,
              reason: result.audit_reason,
              metadata: { code: result.error_code }.compact
            )
            response.headers["Cache-Control"] = CACHE_CONTROL_HEADER
            render json: result.payload, status: result.status
          end
        end

        private

        def allow_unbound_clerk_user?
          true
        end

        def require_portal_link_scope?
          false
        end

        def require_portal_origin_when_configured?
          true
        end
      end
    end
  end
end
