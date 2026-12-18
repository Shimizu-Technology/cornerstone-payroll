# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # A worker's own changes to time still waiting for review (AP-6):
      # withdrawing a pending entry they logged themselves, and asking for a
      # change to a pending shift. Same access as the phone clock; writes
      # recheck it under the clock's locks.
      class EntryChangesController < BaseController
        include RecentVerification

        before_action :require_clock_access!
        before_action :require_active_clock_worker!, only: %i[withdraw request_change]

        rescue_from Timekeeping::PhoneClock::Error, with: :render_entry_change_error
        rescue_from Timekeeping::PhoneClock::AuthorizationError, with: :render_unavailable
        rescue_from Timekeeping::PhoneClock::SessionFencedError, with: :render_session_fenced
        rescue_from ModuleSwitch::Off, with: :module_switched_off

        # GET /api/v1/employee/clock/entry_changes
        def show
          response.headers["Cache-Control"] = "private, no-store"
          render json: service.payload
        end

        # POST /api/v1/employee/clock/entry_changes/withdrawals
        def withdraw
          input = request.request_parameters
          render_result(service.withdraw!(action_key: extract_action_key!, shift_id: input["shift_id"], reason: input["reason"]))
        end

        # POST /api/v1/employee/clock/entry_changes/change_requests
        def request_change
          input = request.request_parameters
          render_result(service.request_change!(
            action_key: extract_action_key!, shift_id: input["shift_id"], reason: input["reason"],
            clocked_in_at: input["clocked_in_at"], clocked_out_at: input["clocked_out_at"],
            unpaid_break_minutes: input["unpaid_break_minutes"]
          ))
        end

        private

        def render_result(result)
          skip_default_audit_log!
          response.headers["X-Idempotent-Replay"] = "true" if result.replayed
          render json: result.payload, status: result.status_code
        end

        def extract_action_key!
          header_value = request.headers["Idempotency-Key"].is_a?(String) ? request.headers["Idempotency-Key"].strip : ""
          body_key = request.request_parameters["action_key"]
          body_value = body_key.is_a?(String) ? body_key.strip : ""
          if header_value.present? && body_value.present? && header_value != body_value
            raise Timekeeping::PhoneClock::ValidationError.new("invalid_action_key", "Idempotency-Key header and action_key body must match.")
          end

          body_value.presence || header_value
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

        def service
          Timekeeping::EmployeeEntryChanges.new(
            link: @employee_link,
            user: current_user,
            azp: @clerk_token_payload&.dig("azp"),
            origin: request_origin,
            impersonated: impersonated_session?,
            verified_session: verified_employee_session,
            verified_assisted_fence_generation: @verified_assisted_fence_generation
          )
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

        def render_entry_change_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
