# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Previews what separating a worker on a date would touch before anyone
      # records it (p3.11): earned time, open work, pending reviews, access that
      # ends and the final-pay deadline. Read-only; hours only, no pay figures.
      class EmployeeSeparationPreviewsController < BaseController
        include FinalPayRehearsalAccess

        # GET /api/v1/admin/employees/:employee_id/separation_preview
        def show
          skip_default_audit_log!
          render json: { separation_preview: rehearsal_service.preview(employee_id: params[:employee_id],
            effective_date: params[:effective_date], separation_kind: params[:separation_kind]) }
        end
      end
    end
  end
end
