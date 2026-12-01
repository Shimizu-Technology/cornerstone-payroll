# frozen_string_literal: true

class SendCredentialExpiryRemindersJob < ApplicationJob
  queue_as :default

  def perform(company_id = nil, switch_id = nil)
    if company_id && switch_id
      return HrTaskSources.scoped(company_id) do
        EmployeeCredentials::ReminderRunner.run_for_company!(company_id, switch_id: switch_id)
      end
    end

    active = TenantScope.as_system(reason: "Discover active credential reminder switches") do
      companies = Company.where.not(id: Company.test_workspace.not_demo.select(:id))
      CompanyModuleSwitch.open.where(key: EmployeeCredentials::ReminderRunner::KEY, company_id: companies.select(:id))
        .pluck(:company_id, :id)
    end
    active.each do |target_company_id, target_switch_id|
      HrTaskSources.scoped(target_company_id) do
        EmployeeCredentials::ReminderRunner.run_for_company!(target_company_id, switch_id: target_switch_id)
      end
    rescue StandardError => error
      Rails.logger.error("[Credential reminder] company=#{target_company_id} error=#{error.class}")
    end
  end
end
