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
          key = task.task_key == W4HrTasks::COPY ? W4HrTasks::KEY : "hr.checklists.client_view"
          ModuleSwitch.with_open!(current_company, key) do
            raise ModuleSwitch::Forbidden, "Only #{task.owner_party == "cornerstone" ? current_company.payroll_firm_name : "the employee"} can handle this task" unless task.owner_party == "client"
            raise ModuleSwitch::Forbidden, "Clients can only mark tasks done" unless params[:status] == "done" || HrComplianceTasks.family_for(task)
          end
        end
      end
    end
  end
end
