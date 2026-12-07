# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Timekeeping period locks (p2.09): list, lock a reviewed date range, and
      # the audited unlock. Timekeeping::PeriodLocks decides who may do each.
      class TimekeepingPeriodLocksController < BaseController
        include RecentVerification

        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::ShiftReview::Error, with: :render_error

        prepend_before_action :set_no_store_cache_headers
        before_action :require_module_enabled!
        before_action :forbid_impersonated_writes!, except: :index

        def index
          render json: service.workspace_payload(company: current_company, actor: current_user)
        end

        def create
          skip_default_audit_log!
          input = request.request_parameters
          render_result service.lock!(
            company: current_company,
            actor: current_user,
            starts_on: input["starts_on"],
            ends_on: input["ends_on"],
            reason: input["reason"],
            action_key: input["action_key"]
          )
        end

        def unlock
          skip_default_audit_log!
          input = request.request_parameters
          render_result service.unlock!(
            company: current_company,
            actor: current_user,
            lock_id: params[:id],
            reason: input["reason"],
            action_key: input["action_key"]
          )
        end

        private

        def service
          @service ||= Timekeeping::PeriodLocks.new
        end

        def render_result(result)
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        def set_no_store_cache_headers
          response.headers["Cache-Control"] = "private, no-store"
        end

        # View As and Clerk "Sign in as" (an "act" claim) sessions are read-only here.
        def forbid_impersonated_writes!
          return unless impersonated_session?

          render json: { code: "impersonation_forbidden", error: "Exit Sign in as or View As before locking or unlocking time." },
            status: :forbidden
        end

        def require_module_enabled!
          return if ModuleSwitch.on?(current_company, Timekeeping::PhoneClock::SWITCH_KEY)

          render_module_switched_off
        end

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
