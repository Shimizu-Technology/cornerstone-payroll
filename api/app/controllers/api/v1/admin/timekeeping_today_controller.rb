# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Today attention and live Who's Working board for staff/admin reviewers (p3.08, #881).
      class TimekeepingTodayController < BaseController
        include RecentVerification

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::TodayAttention::Error, with: :render_today_error

        prepend_before_action :mark_private_no_store
        before_action :refuse_impersonation!
        before_action :require_module_enabled!

        def show
          render json: service.payload(
            company: current_company,
            actor: current_user,
            scope: Timekeeping::TodayAttention::STAFF_SCOPE
          )
        end

        def whos_working
          render json: service.whos_working_payload(
            company: current_company,
            actor: current_user,
            scope: Timekeeping::TodayAttention::STAFF_SCOPE
          )
        end

        private

        def service
          @service ||= Timekeeping::TodayAttention.new
        end

        def mark_private_no_store
          response.headers["Cache-Control"] = "private, no-store"
        end

        # Runs in ApplicationController's callback slot right after authentication/MFA,
        # ahead of ViewAsEnforcement#apply_view_as_grant so both View-As headers and
        # standalone Clerk `act` sessions return 403 view_as_forbidden (never 404).
        def apply_view_as_grant
          Current.real_user = current_user
          return refuse_impersonation! if impersonated_session? || view_as_requested?

          super
        end

        def refuse_impersonation!
          return unless impersonated_session? || view_as_requested?

          render json: {
            code: "view_as_forbidden",
            error: "Support view and Sign in as sessions cannot open Today attention."
          }, status: :forbidden
        end

        def require_module_enabled!
          return if Timekeeping::TodayAttention.available?(current_company)

          render_module_switched_off
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Today attention isn't available for this company." }, status: :not_found
        end

        def render_today_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
