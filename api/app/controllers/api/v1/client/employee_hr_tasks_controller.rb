# frozen_string_literal: true

module Api
  module V1
    module Client
      class EmployeeHrTasksController < BaseController
        include EmployeeHrTaskActions

        rescue_from ModuleSwitch::Forbidden do |error|
          render json: { error: error.message }, status: :forbidden
        end

        private

        def client_audience?
          true
        end

        def revalidate_hr_write!
          revalidate_client_company_write_access!
        end

        def authorize_hr_change!(task)
          ModuleSwitch.with_open!(current_company, "hr.checklists.client_view") do
            raise ModuleSwitch::Forbidden, "Only #{task.owner_party == "cornerstone" ? "Cornerstone" : "the employee"} can handle this task" unless task.owner_party == "client"
            raise ModuleSwitch::Forbidden, "Clients can only mark tasks done" unless params[:status] == "done"
          end
        end
      end
    end
  end
end
