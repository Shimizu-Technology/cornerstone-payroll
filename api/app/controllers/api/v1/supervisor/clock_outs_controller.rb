# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # A time supervisor clocks out a team member who forgot, at the time they
      # actually stopped and with a reason (Phase 2, piece 1). The same
      # Timekeeping::StaffAssistedEntry#clock_out! as staff and client
      # managers, with the supervisor audience: only shifts in the
      # supervisor's own review groups, never their own record (linked or
      # not), never in a locked period or under a settled payroll. The worker
      # sees who clocked them out and why in their time history.
      class ClockOutsController < BaseController
        rescue_from ModuleSwitch::Off, with: :render_module_switched_off
        rescue_from Timekeeping::ShiftReview::Error, with: :render_clock_out_error

        def create
          skip_default_audit_log!
          input = request.request_parameters
          result = Timekeeping::StaffAssistedEntry.new(audience: timekeeping_audience).clock_out!(
            company: current_company,
            actor: current_user,
            employee_id: input["employee_id"],
            shift_id: params[:shift_id],
            action_key: input["action_key"],
            clocked_out_at: input["clocked_out_at"],
            reason: input["reason"],
            impersonated: impersonated_session?
          )
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        private

        def render_module_switched_off
          render json: { code: "module_switched_off", error: "Phone clock is switched off for this company." }, status: :not_found
        end

        def render_clock_out_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
