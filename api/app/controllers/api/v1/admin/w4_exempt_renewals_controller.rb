# frozen_string_literal: true

module Api
  module V1
    module Admin
      class W4ExemptRenewalsController < BaseController
        before_action :disable_http_caching

        # GET /api/v1/admin/w4_exempt_renewals
        def index
          unless ModuleSwitch.on?(current_company, W4PaperEntryService::KEY)
            return render json: { error: "Digital W-4 is not enabled for this company", code: "module_switched_off" }, status: :not_found
          end

          tax_year = parse_tax_year(params[:tax_year])
          as_of = params[:as_of].present? ? EmployeeW4SummaryBuilder.parse_pay_date(params[:as_of]) : PayrollBusinessClock.today

          render json: {
            data: W4ExemptRenewalListService.new(
              company: current_company,
              tax_year: tax_year,
              as_of: as_of
            ).call
          }
        rescue ArgumentError, EmployeeW4SummaryBuilder::InvalidPayDateError => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        private

        def parse_tax_year(raw)
          return nil if raw.blank?

          year = Integer(raw.to_s, 10)
          raise ArgumentError, "Enter a valid tax year" unless year.between?(2020, 2100)

          year
        end

        def disable_http_caching
          response.headers["Cache-Control"] = "private, no-store"
          response.headers["Pragma"] = "no-cache"
        end
      end
    end
  end
end
