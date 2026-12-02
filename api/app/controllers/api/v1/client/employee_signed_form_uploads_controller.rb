# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeSignedFormUploadsController < BaseController
        include SignedFormUploadActions

        private

        def client_audience?
          true
        end

        def i9_access_allowed?
          !Current.view_as_grant && current_user.client? && !current_user.client_viewer?
        end

        def revalidate_upload_write_access!
          revalidate_client_company_write_access!
        end
      end
    end
  end
end
