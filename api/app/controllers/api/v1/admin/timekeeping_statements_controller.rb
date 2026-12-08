# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Staff pay stub requests and links (#880) for every current worker in
      # the company.
      class TimekeepingStatementsController < BaseController
        include WorkerStatementActions

        private

        def statement_scope
          WorkerStatements::STAFF_SCOPE
        end

        def statement_authorizer
          ->(locked_company) { revalidate_current_company_write_access!(company: locked_company) }
        end
      end
    end
  end
end
