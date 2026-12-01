# frozen_string_literal: true

module Api
  module V1
    module Client
      class CompanyCredentialTypesController < BaseController
        include CompanyCredentialTypeActions

        private

        def client_audience?
          true
        end

        def can_manage_credential_types?(_active)
          false
        end
      end
    end
  end
end
