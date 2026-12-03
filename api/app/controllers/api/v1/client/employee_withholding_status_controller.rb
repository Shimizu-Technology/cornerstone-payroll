# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeWithholdingStatusController < BaseController
        def show
          response.headers["Cache-Control"] = "private, no-store"
          return head :not_found unless ModuleSwitch.on?(current_company, W4LockInGuard::KEY)
          return head :forbidden if current_user.client_viewer?

          employee = Employee.where(company_id: current_company_id).find(params[:employee_id])
          date = EmployeeWithholdingLetter.parse_date!(params.require(:on))
          locked = W4WithholdingLetterTimeline.new(employee).active_on(date, prospective_rehire: true).present?
          render json: { data: { locked: locked } }
        rescue Date::Error
          render json: { error: "Enter a valid date" }, status: :unprocessable_content
        end
      end
    end
  end
end
