# frozen_string_literal: true

module Api
  module V1
    module Admin
      # How the selected company uses the time cutoff (W-D): off, remind or
      # lock. Organization admins only (manage_time_tracking_lock); a change
      # needs a fresh step-up. Works while the phone clock is off, so it can be
      # set before a company starts clocking.
      class TimekeepingCutoffModesController < BaseController
        include RecentVerification

        rescue_from Timekeeping::CutoffMode::Error do |error|
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end

        prepend_before_action { response.headers["Cache-Control"] = "private, no-store" }
        before_action :require_lock_administrator!
        before_action :require_step_up!, only: :update

        def show
          render json: Timekeeping::CutoffMode.payload(current_company)
        end

        def update
          skip_default_audit_log!
          input = request.request_parameters
          render json: Timekeeping::CutoffMode.update!(
            company: current_company, actor: current_user, mode: input["mode"], reason: input["reason"],
            expected_version: input["expected_version"]
          )
        end

        private

        def require_lock_administrator!
          return if Timekeeping::LockAuthority.can_administer?(user: current_user, company: current_company)

          render json: { code: "cutoff_mode_forbidden", error: "Only organization admins can change how this company uses the time cutoff." },
            status: :forbidden
        end

        def require_step_up!
          require_direct_recent_verification!(impersonation_error: "Exit Sign in as before changing the time cutoff.")
        end
      end
    end
  end
end
