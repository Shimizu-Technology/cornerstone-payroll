# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      class LettersController < BaseController
        # The base checks the Tax grant first. Read each table inside its own
        # existing scope so each side's tenant policies stay in force.
        skip_around_action :with_tax_staff_scope, only: :index

        def index
          client_id = tax_record_id(params[:client])
          return render_tax_denied(:bad_request, reason: "Invalid client filter") if params[:client].present? && !client_id

          query = TaxLetterListQuery.new(organization: tax_organization, user: current_user, params: params, client_id: client_id)
          payroll = query.payroll_snapshot
          TenantScope.with_tax_staff(tax_organization.id) do
            payload = query.tax_page(payroll)
            tax_audit("read", resource_type: "TaxReturn", metadata: {
              letters: true, searched: params[:q].present?, client_filtered: client_id.present?,
              result_count: payload.fetch(:letters).count { |letter| letter.fetch("kind") == "tax" }
            })
            render json: payload
          end
        rescue TaxLetterListQuery::InvalidCursor
          render_tax_denied(:bad_request, reason: "Invalid letters page")
        end
      end
    end
  end
end
