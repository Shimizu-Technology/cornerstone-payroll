# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      class ClockController < BaseController
        include RecentVerification

        before_action :require_clock_access!
        before_action :require_active_clock_worker!, only: %i[clock_in clock_out]

        rescue_from Timekeeping::PhoneClock::Error, with: :render_clock_error
        rescue_from Timekeeping::PhoneClock::AuthorizationError, with: :render_unavailable
        rescue_from Timekeeping::PhoneClock::SessionFencedError, with: :render_session_fenced
        rescue_from ModuleSwitch::Off, with: :module_switched_off

        def show
          render json: phone_clock.status_payload
        end

        def clock_in
          input = request.request_parameters
          result = phone_clock.clock_in!(
            action_key: extract_action_key!,
            site_id: input["site_id"],
            work_category_id: input["work_category_id"],
            assignment_version: input["assignment_version"]
          )
          skip_default_audit_log!
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        def clock_out
          input = request.request_parameters
          result = phone_clock.clock_out!(
            action_key: extract_action_key!,
            shift_id: input["shift_id"]
          )
          skip_default_audit_log!
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        private

        def require_clock_access!
          return head :not_found if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?
          return module_switched_off unless ModuleSwitch.on?(@employee_link.company, Timekeeping::PhoneClock::SWITCH_KEY)
          return if Timekeeping::PhoneClock.can_view?(
            link: @employee_link,
            user: current_user,
            impersonated: impersonated_session?
          )

          head :not_found
        end

        def require_active_clock_worker!
          return if Timekeeping::PhoneClock.can_clock?(
            link: @employee_link,
            user: current_user,
            impersonated: impersonated_session?
          )

          head :not_found
        end

        def phone_clock
          Timekeeping::PhoneClock.new(
            context: @employee_link,
            actor: current_user,
            link: @employee_link,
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
            raise Timekeeping::PhoneClock::ValidationError.new(
              "invalid_action_key",
              "Idempotency-Key header and action_key body must match."
            )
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

        def render_clock_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
