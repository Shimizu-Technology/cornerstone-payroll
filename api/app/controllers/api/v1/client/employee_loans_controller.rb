# frozen_string_literal: true

module Api
  module V1
    module Client
      # GET /api/v1/client/employee_loans: who has a loan being taken out of
      # their pay in this company (ClientLoanDeductions). Every client login of
      # the company already sees pay amounts and the Installment Loans report,
      # view-only logins included, so this needs no new permission.
      class EmployeeLoansController < BaseController
        def index
          response.headers["Cache-Control"] = "private, no-store"
          render json: { data: ClientLoanDeductions.for(current_company) }
        end
      end
    end
  end
end
