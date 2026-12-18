# frozen_string_literal: true

module Api
  module V1
    module Admin
      # A company's scheduled clocking rules and hours alert thresholds
      # (p3.02, #875). Open for demo companies and for real companies with
      # timekeeping.clock_rules on (Timekeeping::ClockRules.available?);
      # otherwise both actions answer 404.
      class TimekeepingClockRulesController < BaseController
        include RecentVerification

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::PhoneClock::Error, with: :render_error
        rescue_from Timekeeping::TimeOnly::AuthorizationError, with: :render_module_switched_off

        prepend_before_action :mark_private_no_store
        before_action :require_module_enabled!
        before_action :forbid_impersonated_writes!, only: :update

        def show
          render json: Timekeeping::ClockRules.show_payload(company: current_company)
        end

        def update
          skip_default_audit_log!
          render json: Timekeeping::ClockRules.update!(
            company: current_company, actor: current_user, params: request.request_parameters,
            authorize: ->(locked_company) { revalidate_current_company_write_access!(company: locked_company, capability: :manage_client_configuration) }
          )
        end

        private

        def mark_private_no_store
          response.headers["Cache-Control"] = "private, no-store"
        end

        # View As and Clerk "Sign in as" (an "act" claim) sessions are read-only here.
        def forbid_impersonated_writes!
          return unless impersonated_session?

          render json: { code: "impersonation_forbidden", error: "Exit Sign in as or View As before changing clock rules." },
            status: :forbidden
        end

        def require_module_enabled!
          return if Timekeeping::ClockRules.available?(current_company)

          render_module_switched_off
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Clock rules are switched off for this company." }, status: :not_found
        end

        def render_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
