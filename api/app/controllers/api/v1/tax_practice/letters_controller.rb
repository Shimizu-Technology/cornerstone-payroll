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
          return invalid_filter("Invalid client filter") if params[:client].present? && !client_id

          query = TaxLetterListQuery.new(organization: tax_organization, user: current_user, params: params, client_id: client_id)
          payroll = query.payroll_snapshot
          TenantScope.with_tax_staff(tax_organization.id) do
            payload, tax_total = query.tax_page(payroll)
            record_tax_audit!("read", resource_type: "TaxReturn", http_status: 200, metadata: {
              letters: true, total: tax_total, searched: params[:q].present?, client_filtered: client_id.present?,
              result_count: payload.fetch(:letters).count { |letter| letter.fetch("kind") == "tax" }
            })
            render json: payload
          end
        rescue TaxLetterListQuery::InvalidCursor
          invalid_filter("Invalid letters page")
        end

        private

        def invalid_filter(message)
          TenantScope.with_tax_staff(tax_organization.id) do
            record_tax_audit!("read", outcome: "error", http_status: 422, resource_type: "TaxReturn", reason: message)
            render json: { error: message }, status: :unprocessable_content
          end
        end
      end
    end
  end
end
