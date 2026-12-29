# frozen_string_literal: true

module Api
  module V1
    module Client
      # GET /api/v1/client/employee_loans?period=<ref>: who has a loan being
      # taken out of their pay in this company on that period's payday
      # (ClientLoanDeductions). Every client login of the company already sees
      # pay amounts and the Installment Loans report, view-only logins
      # included, so this needs no new permission. With no period (an older
      # open tab), the payday is the next one on the company's pay schedule,
      # else today.
      class EmployeeLoansController < BaseController
        def index
          response.headers["Cache-Control"] = "private, no-store"
          pay_date = payday
          return render json: { error: "Pay period not found" }, status: :not_found unless pay_date

          render json: { data: ClientLoanDeductions.for(current_company, pay_date: pay_date) }
        end

        private

        def payday
          catalog = PayrollSubmissions::Catalog.new(company: current_company)
          if params[:period].present?
            entry = catalog.resolve(params[:period])
            return entry && (catalog.pay_date_for(entry) || entry.end_date)
          end

          catalog.next_scheduled_entry(on_or_after: catalog.today)&.pay_date || PayrollBusinessClock.today
        end
      end
    end
  end
end
