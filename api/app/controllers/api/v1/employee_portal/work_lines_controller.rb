# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # Practice work lines (p2.03): Log my day and splitting a completed clock
      # session across clients, categories and tasks. Same access as the phone
      # clock; writes recheck it under the clock's locks.
      class WorkLinesController < BaseController
        include RecentVerification

        before_action :require_clock_access!
        before_action :require_active_clock_worker!, only: %i[create_day_log split_shift]

        rescue_from Timekeeping::WorkLines::Error, with: :render_work_lines_error
        rescue_from Timekeeping::PhoneClock::Error, with: :render_work_lines_error
        rescue_from Timekeeping::PhoneClock::AuthorizationError, with: :render_unavailable
        rescue_from Timekeeping::PhoneClock::SessionFencedError, with: :render_session_fenced
        rescue_from ModuleSwitch::Off, with: :module_switched_off

        # GET /api/v1/employee/work_lines
        def show
          response.headers["Cache-Control"] = "private, no-store"
          render json: worker.payload
        end

        # POST /api/v1/employee/work_lines/day_logs
        def create_day_log
          input = request.request_parameters
          result = worker.submit_day_log!(action_key: extract_action_key!, work_date: input["work_date"], lines: input["lines"])
          render_result(result)
        end

        # POST /api/v1/employee/work_lines/shifts/:shift_id/split
        def split_shift
          input = request.request_parameters
          result = worker.split_shift!(action_key: extract_action_key!, shift_id: params[:shift_id], lines: input["lines"])
          render_result(result)
        end

        private

        def render_result(result)
          skip_default_audit_log!
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        def require_clock_access!
          return head :not_found if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?
          return module_switched_off unless ModuleSwitch.on?(@employee_link.company, Timekeeping::PhoneClock::SWITCH_KEY)
          return if Timekeeping::PhoneClock.can_view?(link: @employee_link, user: current_user, impersonated: impersonated_session?)

          head :not_found
        end

        def require_active_clock_worker!
          return if Timekeeping::PhoneClock.can_clock?(link: @employee_link, user: current_user, impersonated: impersonated_session?)

          head :not_found
        end

        def worker
          Timekeeping::WorkLines::Worker.new(
            link: @employee_link,
            user: current_user,
            azp: @clerk_token_payload&.dig("azp"),
            origin: request_origin,
            impersonated: impersonated_session?,
            verified_session: verified_employee_session,
            verified_assisted_fence_generation: @verified_assisted_fence_generation
          )
        end

        def extract_action_key!
          header_key = request.headers["Idempotency-Key"]
          body_key = request.request_parameters["action_key"]
          header_value = header_key.is_a?(String) ? header_key.strip : ""
          body_value = body_key.is_a?(String) ? body_key.strip : ""
          if header_value.present? && body_value.present? && header_value != body_value
            raise Timekeeping::WorkLines::ValidationError.new("invalid_action_key", "Idempotency-Key header and action_key body must match.")
          end

          body_value.presence || header_value
        end

        def module_switched_off
          render json: { code: "module_switched_off" }, status: :not_found
        end

        def render_session_fenced
          render json: EmployeeLinks::SessionFence::SIGN_IN_AGAIN, status: :unauthorized
        end

        def render_unavailable
          head :not_found
        end

        def render_work_lines_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
