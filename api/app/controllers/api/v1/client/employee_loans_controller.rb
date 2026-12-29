# frozen_string_literal: true

module Api
  module V1
    module Client
      # GET /api/v1/client/employee_loans: who has a loan taken out of their
      # pay in this company (ClientLoanDeductions), for logins that can send
      # payroll changes. It shows each loan's amount per payday and how often
      # it's taken, which the Installment Loans report doesn't, so a view-only
      # login is refused.
      class EmployeeLoansController < BaseController
        def index
          response.headers["Cache-Control"] = "private, no-store"
          return head :forbidden if current_user.client_viewer?

          render json: { data: ClientLoanDeductions.for(current_company) }
        end
      end
    end
  end
end
