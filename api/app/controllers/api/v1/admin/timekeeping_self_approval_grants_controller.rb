# frozen_string_literal: true

module Api
  module V1
    module Admin
      # "Approvers can approve their own time", turned on per named approver
      # (Timekeeping::SelfApprovalGrants). Staff with Client management only;
      # turning it on or off needs a fresh sign-in check. Works while the phone
      # clock is off, so it can be set up before a company starts clocking.
      class TimekeepingSelfApprovalGrantsController < BaseController
        include RecentVerification

        rescue_from Timekeeping::SelfApprovalGrants::Error do |error|
          render json: { code: error.code, error: error.message }, status: error.status
        end

        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :require_administrator!
        before_action :require_step_up!, except: :index

        def index
          render json: service.workspace_payload
        end

        def create
          skip_default_audit_log!
          input = request.request_parameters
          render json: { grant: service.grant!(user_id: input["user_id"], reason: input["reason"]) }, status: :created
        end

        def revoke
          skip_default_audit_log!
          render json: { grant: service.revoke!(grant_id: params[:id], reason: request.request_parameters["reason"]) }
        end

        private

        def service
          Timekeeping::SelfApprovalGrants.new(company: current_company, actor: current_user)
        end

        def require_administrator!
          return if Timekeeping::SelfApprovalGrants.can_administer?(user: current_user, company: current_company)

          render json: { code: "self_approval_grants_forbidden", error: "Only staff with Client management for this company can change this." },
            status: :forbidden
        end

        def require_step_up!
          require_direct_recent_verification!(impersonation_error: "Exit Sign in as before changing who may approve their own time.")
        end
      end
    end
  end
end
