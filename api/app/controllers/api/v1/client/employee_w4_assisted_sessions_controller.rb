# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeW4AssistedSessionsController < BaseController
        include EmployeeW4AssistedActions

        private

        # Covers in_person_copy too: Clerk Sign in as gets the same refusal as
        # the other client form writes (ClientPortalAccess).
        def require_assisted_write_access!
          return true if refuse_impersonated_client_form_write!

          revalidate_client_company_write_access!
          performed?
        end

        def assisted_write_lock_callback
          -> { revalidate_client_company_write_access! }
        end
      end
    end
  end
end
