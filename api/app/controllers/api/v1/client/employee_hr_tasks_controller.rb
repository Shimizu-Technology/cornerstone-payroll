# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeHrTasksController < BaseController
        include EmployeeHrTaskActions

        private

        def client_audience?
          true
        end

        def revalidate_hr_write!
          revalidate_client_company_write_access!
        end

        def authorize_hr_change!(task)
          ModuleSwitch.with_open!(current_company, "hr.checklists.client_view") do
            unless task.owner_party == "client" && params[:status] == "done"
              raise ClientPortalAccess::CompanyWriteAccessChanged
            end
          end
        end
      end
    end
  end
end
