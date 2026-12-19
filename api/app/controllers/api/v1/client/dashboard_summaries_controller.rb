# frozen_string_literal: true

module Api
  module V1
    module Client
      # B-04: GET /api/v1/client/dashboard_summary. Answers { enabled: false }
      # and the next payday while payroll.firm_ops is off (or on a practice
      # copy), so those companies keep the existing dashboard. ?fields=counts
      # returns only pending_changes and attention_items ({ enabled: false } when off).
      class DashboardSummariesController < BaseController
        def show
          response.headers["Cache-Control"] = "private, no-store"
          summary = ClientDashboardSummary.new(company: current_company, user: current_user)
          render json: { data: summary.call(counts_only: params[:fields] == "counts") }
        end
      end
    end
  end
end
