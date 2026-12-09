# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # GET/PATCH /api/v1/employee/kiosk_pin (#877): the worker's own time clock
      # number and PIN status, and a PIN change behind a recent sign-in check.
      # Only for a worker who can use the phone clock; everyone else gets the
      # usual bare 404. A worker with no active kiosk number reads null and
      # can't change anything. The PIN is never sent back.
      class KioskPinController < BaseController
        include RecentVerification

        before_action :set_no_store_headers!
        before_action :require_kiosk_pin_access!
        before_action :require_active_clock_worker!, only: %i[update generate]
        before_action :require_recent_verification!, only: %i[update generate]

        rescue_from Timekeeping::Kiosk::Error, with: :render_pin_error
        rescue_from Timekeeping::PhoneClock::SessionFencedError, with: :render_session_fenced
        rescue_from ModuleSwitch::Off, with: :module_switched_off
        rescue_from Timekeeping::KioskLookupKey::KeyUnavailable, with: :render_unavailable

        def show
          render json: { kiosk_pin: service.worker_payload(link: @employee_link) }
        end

        def update
          skip_default_audit_log!
          input = request.request_parameters
          render json: {
            kiosk_pin: service.change_own_pin!(
              link: @employee_link,
              user: current_user,
              pin: input["pin"],
              pin_confirmation: input["pin_confirmation"],
              impersonated: impersonated_session?,
              verified_session: verified_employee_session,
              verified_assisted_fence_generation: @verified_assisted_fence_generation
            )
          }
        end

        def generate
          skip_default_audit_log!
          render json: service.generate_own_pin!(
            link: @employee_link,
            user: current_user,
            impersonated: impersonated_session?,
            verified_session: verified_employee_session,
            verified_assisted_fence_generation: @verified_assisted_fence_generation
          )
        end

        private

        def set_no_store_headers!
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
        end

        def service
          @service ||= Timekeeping::KioskPinHelp.new
        end

        # The same gates as the phone clock: a former worker in their access
        # window can read, only an active worker can change the PIN.
        def require_kiosk_pin_access!
          return head :not_found if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?
          return module_switched_off unless Timekeeping::KioskPinHelp.self_service_available?(@employee_link.company)

          head :not_found unless Timekeeping::PhoneClock.can_view?(
            link: @employee_link,
            user: current_user,
            impersonated: impersonated_session?
          )
        end

        def require_active_clock_worker!
          head :not_found unless Timekeeping::PhoneClock.can_clock?(
            link: @employee_link,
            user: current_user,
            impersonated: impersonated_session?
          )
        end

        def render_pin_error(error)
          return head :not_found if error.status == :not_found

          response.set_header("Retry-After", error.retry_after.to_s) if error.retry_after
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end

        def render_session_fenced
          render json: EmployeeLinks::SessionFence::SIGN_IN_AGAIN, status: :unauthorized
        end

        def module_switched_off
          render json: { code: "module_switched_off" }, status: :not_found
        end

        def render_unavailable
          render json: { code: "kiosk_unavailable", error: "Time clock PINs are temporarily unavailable." }, status: :service_unavailable
        end
      end
    end
  end
end
