# frozen_string_literal: true

module Api
  module V1
    module Admin
      class RemittanceQueueController < ApplicationController
        include CompanyRlsScoped
        before_action :require_queue_access

        def show
          payload = nil
          ApplicationRecord.with_connection do |connection|
            connection.transaction(requires_new: true) do
              connection.execute("SET LOCAL statement_timeout = '5s'")
              payload = query.page if query.available?
              raise ActiveRecord::Rollback
            end
          end
          return head :not_found unless payload

          render json: payload
        rescue RemittanceQueueQuery::InvalidCursor => error
          render json: { error: error.message }, status: :unprocessable_entity
        rescue ActiveRecord::QueryCanceled, RemittanceQueueQuery::TimeBudgetExceeded
          render json: { error: "The remittance queue took too long to load. Try again." }, status: :service_unavailable
        end

        def availability
          render json: { available: query.available? }
        end

        private

        def require_queue_access
          response.headers["Cache-Control"] = "private, no-store"
          return head :not_found if Current.view_as_grant
          return head :forbidden unless current_user&.payroll_access_allowed? && StaffRolePolicy.allowed?(current_user, :payroll_operations)

          organization_id = request.headers["X-Organization-Id"].presence
          head :forbidden if organization_id && organization_id != current_user.organization_id.to_s
        end

        def query
          @query ||= RemittanceQueueQuery.new(user: current_user, **params.permit(:cursor, :per_page).to_h.symbolize_keys)
        end

        def rls_system_reason
          "Remittance queue spans authorized live companies"
        end
      end
    end
  end
end
