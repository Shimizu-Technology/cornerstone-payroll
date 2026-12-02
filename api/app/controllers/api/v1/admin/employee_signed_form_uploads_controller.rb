# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeSignedFormUploadsController < BaseController
        include SignedFormUploadActions

        private

        def client_audience?
          false
        end

        def i9_access_allowed?
          !Current.view_as_grant && StaffRolePolicy.allowed?(current_user, :manage_i9_verification)
        end

        def revalidate_upload_write_access!
          revalidate_current_company_write_access!
        end
      end
    end
  end
end
