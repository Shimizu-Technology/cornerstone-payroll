# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff record IRS TIN Matching results they got from the IRS site
      # (onboarding spec v5 §8.1). No taxpayer ID or name is sent or stored:
      # the result is tied to the worker's current name and TIN by keyed
      # hashes (TinMatchStatus).
      class EmployeeTinMatchResultsController < BaseController
        before_action :set_employee

        rescue_from TinMatchStatus::Invalid do |error|
          render json: { error: error.message }, status: :unprocessable_content
        end

        rescue_from TinMatchStatus::SubjectChanged do |error|
          @employee.reload
          render json: { error: error.message, code: "tin_match_subject_changed", data: payload }, status: :conflict
        end

        rescue_from KeyError do
          render json: { error: "TIN matching isn't available right now." }, status: :service_unavailable
        end

        def index
          skip_default_audit_log!
          render json: { data: payload }
        end

        def create
          Current.prevent_view_as_side_effects!
          TinMatchStatus.record!(employee: @employee, actor: current_user, result: params[:result],
            source: params[:source], checked_on: params[:checked_on], subject_version: params[:subject_version]) do
            revalidate_current_company_write_access!
          end
          # The status in the response is for the employee as recorded, not as
          # read before the lock.
          @employee.reload
          skip_default_audit_log!
          render json: { data: payload }, status: :created
        end

        private

        def set_employee
          @employee = Employee.where(company_id: current_company_id).find_by(id: params[:employee_id])
          render json: { error: "Employee not found" }, status: :not_found unless @employee
        end

        # subject_version: the current name and TIN, as an opaque version that
        # create needs back (TinMatchStatus.subject_version).
        def payload
          rows = EmployeeTinMatchResult.where(company_id: current_company_id, employee_id: @employee.id)
            .includes(:recorded_by_user).order(created_at: :desc, id: :desc).limit(20)
          {
            status: TinMatchStatus.for(@employee),
            subject_version: current_subject_version,
            history: rows.map do |row|
              { id: row.id, result: row.result, source: row.source, checked_on: row.checked_on.iso8601,
                recorded_by_name: row.recorded_by_user&.name, recorded_at: row.created_at.utc.iso8601 }
            end
          }
        end

        # nil while the comparison key can't be read: nothing can be recorded
        # then (create answers 503), but the history still shows.
        def current_subject_version
          TinMatchStatus.subject_version(@employee)
        rescue KeyError
          nil
        end
      end
    end
  end
end
