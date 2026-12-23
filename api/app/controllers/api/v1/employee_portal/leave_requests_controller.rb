# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # A worker's own leave requests (#878): request time off, cancel a
      # request still waiting for review, and undo that cancellation. Like a
      # clock-out's shift_id, the request ID travels in the body and is looked
      # up only under the presenting link's own clock subject. Writes take
      # PhoneClock's fenced worker path, so the worker, link and session fence
      # are rechecked under lock. No leave balance is shown or changed.
      class LeaveRequestsController < BaseController
        include RecentVerification

        before_action :require_leave_access!
        before_action :require_active_worker!, only: %i[create cancel undo_cancel]

        # Later handlers win, so each specific error follows its parent. A
        # request that isn't this worker's is a bare 404, like every other
        # employee lookup.
        rescue_from Timekeeping::PhoneClock::Error, with: :render_leave_error
        rescue_from Timekeeping::PhoneClock::AuthorizationError, with: :render_unavailable
        rescue_from Timekeeping::PhoneClock::SessionFencedError, with: :render_session_fenced
        rescue_from Timekeeping::Assignments::Error, with: :render_leave_error
        rescue_from Timekeeping::Assignments::NotFoundError, with: :render_unavailable
        rescue_from ModuleSwitch::Off, with: :module_switched_off

        def index
          render json: service.worker_payload(company: @employee_link.company, employee: @employee_link.employee)
        end

        def create
          skip_default_audit_log!
          input = request.request_parameters
          request_payload = service.submit!(
            phone_clock: phone_clock,
            params: {
              leave_type: input["leave_type"],
              other_description: input["other_description"],
              note: input["note"],
              start_date: input["start_date"],
              end_date: input["end_date"],
              partial_day: input["partial_day"],
              start_time_minutes: input["start_time_minutes"],
              end_time_minutes: input["end_time_minutes"]
            }
          )
          render json: { leave_request: request_payload }, status: :created
        end

        def cancel
          skip_default_audit_log!
          input = request.request_parameters
          request_payload = service.cancel!(phone_clock: phone_clock, id: input["id"], expected_version: input["expected_version"])
          render json: { leave_request: request_payload }
        end

        def undo_cancel
          skip_default_audit_log!
          input = request.request_parameters
          request_payload = service.undo_cancel!(phone_clock: phone_clock, id: input["id"], expected_version: input["expected_version"])
          render json: { leave_request: request_payload }
        end

        private

        def service
          @service ||= Timekeeping::LeaveRequests.new
        end

        def require_leave_access!
          return head :not_found if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?
          # Time off is for employees: a 1099 contractor has no leave to request.
          return head :not_found if @employee_link.employee&.contractor?
          return module_switched_off unless Timekeeping::LeaveRequests.available?(@employee_link.company)
          return if Timekeeping::PhoneClock.can_view?(link: @employee_link, user: current_user, impersonated: impersonated_session?)

          head :not_found
        end

        def require_active_worker!
          return if Timekeeping::PhoneClock.can_clock?(link: @employee_link, user: current_user, impersonated: impersonated_session?)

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

        def module_switched_off
          render json: { code: "module_switched_off" }, status: :not_found
        end

        def render_session_fenced
          render json: EmployeeLinks::SessionFence::SIGN_IN_AGAIN, status: :unauthorized
        end

        def render_unavailable
          head :not_found
        end

        def render_leave_error(error)
          render json: { code: error.code, error: error.message }.merge(error.details), status: error.status
        end
      end
    end
  end
end
