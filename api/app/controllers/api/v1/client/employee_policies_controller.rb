# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeePoliciesController < BaseController
        include EmployeePolicyActions

        private

        def client_audience?
          true
        end

        def revalidate_policy_write!
          revalidate_client_company_write_access!
        end
      end
    end
  end
end
