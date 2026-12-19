# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeSignedFormUploadsController < BaseController
        include SignedFormUploadActions
        include RecentVerification

        private

        def client_audience?
          true
        end

        # 8 CFR 274a.2(b)(4): client users never access Form I-9 scans until a
        # per-user designated client I-9 manager role exists.
        def i9_access_allowed?
          false
        end

        def revalidate_upload_write_access!
          revalidate_client_company_write_access!
        end
      end
    end
  end
end
