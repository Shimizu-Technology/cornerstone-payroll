# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # The active cutoff notice on the phone clock (p3.06, #879). Same gate as
      # the phone clock, plus the cutoff switch. Keyed to the employee, so an
      # acknowledgment on a kiosk already counts here and the other way round.
      class CutoffNoticesController < BaseController
        include RecentVerification

        before_action :require_clock_access!
        before_action :require_active_clock_worker!, only: :acknowledge
        before_action :require_cutoff_enabled!

        rescue_from Timekeeping::Cutoff::Error, with: :render_cutoff_error
        rescue_from ModuleSwitch::Off, with: :render_cutoff_off

        def show
          response.headers["Cache-Control"] = "private, no-store"
          render json: { cutoff_notice: Timekeeping::Cutoff.worker_notice(company: company, employee: @employee_link.employee) }
        end

        def acknowledge
          skip_default_audit_log!
          response.headers["Cache-Control"] = "private, no-store"
          input = request.request_parameters
          notice = Timekeeping::Cutoff.acknowledge!(
            company: company, notice_id: input["notice_id"], stage: input["stage"], surface: "phone",
            employee: @employee_link.employee
          )
          render json: { cutoff_notice: notice }
        end

        private

        def company
          @employee_link.company
        end

        def require_clock_access!
          return head :not_found if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?
          return render_cutoff_off unless ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)
          return if Timekeeping::PhoneClock.can_view?(link: @employee_link, user: current_user, impersonated: impersonated_session?)

          head :not_found
        end

        # The same worker rule as a punch: a former employee can read, never acknowledge.
        def require_active_clock_worker!
          return if Timekeeping::PhoneClock.can_clock?(link: @employee_link, user: current_user, impersonated: impersonated_session?)

          head :not_found
        end

        def require_cutoff_enabled!
          render_cutoff_off unless Timekeeping::Cutoff.enabled?(company)
        end

        def render_cutoff_off
          render json: { code: "module_switched_off" }, status: :not_found
        end

        def render_cutoff_error(error)
          render json: { code: error.code, error: error.message }, status: error.status
        end
      end
    end
  end
end
