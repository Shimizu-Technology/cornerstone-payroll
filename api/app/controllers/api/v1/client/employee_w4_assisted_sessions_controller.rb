# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeW4AssistedSessionsController < BaseController
        include EmployeeW4AssistedActions

        private

        def require_assisted_write_access!
          revalidate_client_company_write_access!
          performed?
        end
      end
    end
  end
end
