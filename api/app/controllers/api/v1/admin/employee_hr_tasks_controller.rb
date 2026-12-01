# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeHrTasksController < BaseController
        include EmployeeHrTaskActions

        private

        def client_audience?
          false
        end

        def revalidate_hr_write!
          revalidate_current_company_write_access!
        end

        def authorize_hr_change!(_task)
          # Staff access is checked by the endpoint capability and revalidated
          # under the company and identity locks.
        end
      end
    end
  end
end
