# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Who may lock time for the selected company (W-D). Organization admins
      # only (manage_time_tracking_lock); giving or removing a grant needs a
      # fresh step-up. Works while the phone clock is off, so it can be set up
      # before a company starts clocking.
      class TimekeepingLockGrantsController < BaseController
        include RecentVerification

        rescue_from Timekeeping::LockGrants::Error do |error|
          render json: { code: error.code, error: error.message }, status: error.status
        end

        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :require_lock_administrator!
        before_action :require_step_up!, except: :index

        def index
          render json: service.workspace_payload
        end

        def create
          skip_default_audit_log!
          input = request.request_parameters
          render json: { grant: service.grant!(user_id: input["user_id"], reason: input["reason"], expires_on: input["expires_on"]) },
            status: :created
        end

        def revoke
          skip_default_audit_log!
          render json: { grant: service.revoke!(grant_id: params[:id], reason: request.request_parameters["reason"]) }
        end

        private

        def service
          Timekeeping::LockGrants.new(company: current_company, actor: current_user)
        end

        def require_lock_administrator!
          return if Timekeeping::LockAuthority.can_administer?(user: current_user, company: current_company)

          render json: { code: "lock_grants_forbidden", error: "Only organization admins can choose who may lock time." }, status: :forbidden
        end

        def require_step_up!
          require_direct_recent_verification!(impersonation_error: "Exit Sign in as before changing who may lock time.")
        end
      end
    end
  end
end
