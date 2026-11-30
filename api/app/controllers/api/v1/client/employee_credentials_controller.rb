# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeCredentialsController < BaseController
        include EmployeeCredentialActions

        private

        def client_audience?
          true
        end

        def revalidate_credential_write!
          revalidate_client_company_write_access!
        end
      end
    end
  end
end
