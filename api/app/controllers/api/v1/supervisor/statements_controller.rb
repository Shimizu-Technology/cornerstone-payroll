# frozen_string_literal: true

module Api
  module V1
    module Supervisor
      # Pay stub links (#880) for a company-scoped time supervisor: only
      # current workers in their own review groups, never themselves, and only
      # to the worker's email on file. The supervisor sees names, pay dates and
      # delivery counts; never pay, the PDF, the link or the address.
      class StatementsController < BaseController
        include WorkerStatementActions

        private

        def statement_scope
          WorkerStatements::SUPERVISOR_SCOPE
        end

        def statement_authorizer
          locked_supervisor_authorizer
        end
      end
    end
  end
end
