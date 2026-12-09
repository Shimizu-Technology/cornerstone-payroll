# frozen_string_literal: true

module Api
  module V1
    module EmployeePortal
      # The worker's own hours for a pay period by client, category and task,
      # with CSV and PDF downloads (p2.04). Same access as the phone clock
      # screen; the subject is always the request's own link.
      class WorkSummaryController < BaseController
        include RecentVerification
        include WorkSummaryResponses

        before_action :require_clock_access!

        rescue_from Timekeeping::WorkSummary::Error, with: :render_work_summary_error
        rescue_from ModuleSwitch::Off, with: :module_switched_off

        # GET /api/v1/employee/work_summary?period=2026-11-16..2026-11-29
        def show
          render_work_summary(summary)
        end

        # GET /api/v1/employee/work_summary/csv
        def csv
          send_work_summary(summary, "csv", audit: method(:audit_download!))
        end

        # GET /api/v1/employee/work_summary/pdf
        def pdf
          send_work_summary(summary, "pdf", audit: method(:audit_download!))
        end

        private

        def summary
          Timekeeping::WorkSummary.for_employee(link: @employee_link)
        end

        def require_clock_access!
          return head :not_found if impersonated_session? || Current.view_as_grant.present? || @employee_link.nil?
          return module_switched_off unless ModuleSwitch.on?(@employee_link.company, Timekeeping::PhoneClock::SWITCH_KEY)
          return if Timekeeping::PhoneClock.can_view?(link: @employee_link, user: current_user, impersonated: impersonated_session?)

          head :not_found
        end

        def audit_download!(action:, metadata:)
          company = @employee_link.company
          AuditLog.record!(
            user: current_user, organization_id: company.organization_id, company_id: company.id, action: action,
            record_type: "EmployeeAccountLink", record_id: @employee_link.id, event_category: "employee_portal",
            metadata: metadata.merge(employee_account_link_id: @employee_link.id, employee_id: @employee_link.employee_id)
          )
        end

        def module_switched_off
          render json: { code: "module_switched_off" }, status: :not_found
        end
      end
    end
  end
end
