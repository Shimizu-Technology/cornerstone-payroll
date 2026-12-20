# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # The active cutoff notice on the phone clock (p3.06, #879). Same gate as
      # the phone clock, plus a time cutoff mode other than off. Keyed to the employee, so an
      # acknowledgment on a kiosk already counts here and the other way round.
      class CutoffNoticesController < BaseController
        include RecentVerification

        before_action :require_clock_access!
        before_action :require_active_clock_worker!, only: :acknowledge
        before_action :require_cutoff_enabled!

        rescue_from Timekeeping::Cutoff::Error, with: :render_cutoff_error
        rescue_from ModuleSwitch::Off, with: :render_cutoff_off

        def show
          employee = @employee_link.employee
          render json: {
            cutoff_notice: Timekeeping::Cutoff.worker_notice(company: company, employee: employee),
            waiting_for_approval: Timekeeping::Cutoff.worker_waiting_for_approval(company: company, employee: employee)
          }
        end

        def acknowledge
          skip_default_audit_log!
          input = request.request_parameters
          notice = Timekeeping::Cutoff.acknowledge!(
            company: company, notice_id: input["notice_id"], stage: input["stage"], surface: "phone",
            employee: @employee_link.employee, verify_actor: method(:reverify_worker_under_lock!)
          )
          render json: { cutoff_notice: notice }
        end

        private

        # The base controller's no-store runs before every other check, so
        # this one setter keeps the notice private to the worker's browser on
        # every response, errors included.
        def set_employee_portal_no_store
          response.headers["Cache-Control"] = "private, no-store"
        end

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

        # The same locked recheck as a punch (Timekeeping::PhoneClock): lock
        # Employee -> User -> EmployeeAccountLink, then require the worker to
        # still be an active, unfenced clock worker. A link revoked, a user
        # deactivated or a sign-in fenced after this request authenticated
        # cannot record an acknowledgment.
        def reverify_worker_under_lock!(locked_company)
          employee = Employee.lock("FOR SHARE").find_by(id: @employee_link.employee_id, company_id: locked_company.id)
          user = User.lock("FOR SHARE").find_by(id: current_user.id)
          link = EmployeeAccountLink.lock("FOR SHARE").find_by(id: @employee_link.id, company_id: locked_company.id)
          eligible = employee && user && link && Timekeeping::PhoneClock.can_clock?(
            link: link, user: user, impersonated: impersonated_session?, company: locked_company, employee: employee,
            check_switch: false, retire_windows: false
          )
          raise Timekeeping::Cutoff::Error.new("clock_unavailable", "Clock access is unavailable.", status: :not_found) unless eligible

          session = verified_employee_session
          fenced = EmployeeLinks::SessionFence.fenced_for_locked_user?(user, verified_session: session) ||
            (session&.session_id.present? && @verified_assisted_fence_generation != user.assisted_session_fence_generation)
          return unless fenced

          fence = EmployeeLinks::SessionFence::SIGN_IN_AGAIN
          raise Timekeeping::Cutoff::Error.new(fence.fetch(:code), fence.fetch(:error), status: :unauthorized)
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
