# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeCredentialsController < BaseController
        include EmployeeCredentialActions

        private

        def client_audience?
          false
        end

        def revalidate_credential_write!
          revalidate_current_company_write_access!
        end
      end
    end
  end
end
