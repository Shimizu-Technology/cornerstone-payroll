# frozen_string_literal: true

module Api
  module V1
    module Client
      class CompanyPoliciesController < BaseController
        include CompanyPolicyActions

        private

        def client_audience?
          true
        end

        def can_manage_policies?(_active)
          false
        end
      end
    end
  end
end
