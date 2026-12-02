# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeW9Controller < BaseController
        include EmployeeW9Actions

        private

        def client_audience?
          true
        end

        def revalidate_w9_write_access!
          revalidate_client_company_write_access!
        end
      end
    end
  end
end
