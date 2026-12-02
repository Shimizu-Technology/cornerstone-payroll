# frozen_string_literal: true

module Api
  module V1
    module Client
      class W4ExemptRenewalsController < BaseController
        before_action :disable_http_caching

        # GET /api/v1/client/w4_exempt_renewals
        def index
          unless ModuleSwitch.on?(current_company, W4PaperEntryService::KEY)
            return render json: { error: "Digital W-4 is not enabled for this company", code: "module_switched_off" }, status: :not_found
          end

          return head :forbidden if current_user.client_viewer?

          tax_year = params[:tax_year].present? ? Integer(params[:tax_year].to_s, 10) : nil
          report = W4ExemptRenewalListService.new(
            company: current_company,
            tax_year: tax_year,
            audience: :client
          ).call
          render json: { data: report }
        rescue ArgumentError
          render json: { error: "Enter a valid tax year" }, status: :unprocessable_entity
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
