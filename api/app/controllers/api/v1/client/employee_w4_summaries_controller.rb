# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeW4SummariesController < BaseController
        before_action :disable_http_caching

        def show
          unless ModuleSwitch.on?(current_company, "hr.w4_summary") &&
              ModuleSwitch.on?(current_company, "hr.checklists.client_view")
            return render json: { error: "W-4 summary is not enabled for this company", code: "module_switched_off" }, status: :not_found
          end

          employee = Employee.where(company_id: current_company_id).includes(:department, :company).find_by(id: params[:employee_id])
          return render json: { error: "Employee not found" }, status: :not_found unless employee

          pay_date = EmployeeW4SummaryBuilder.parse_pay_date(params[:pay_date])
          render json: {
            data: EmployeeW4SummaryBuilder.new(employee: employee, as_of_pay_date: pay_date, audience: :client,
              viewer: current_user).call
          }
        rescue EmployeeW4SummaryBuilder::InvalidPayDateError => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        private

        def disable_http_caching
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
        end
      end
    end
  end
end
