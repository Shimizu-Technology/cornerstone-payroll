# frozen_string_literal: true

class NotifyDueW4ReviewsJob < ApplicationJob
  queue_as :default
  retry_on StandardError, wait: :polynomially_longer, attempts: 3

  def perform
    company_ids = TenantScope.as_system(reason: "Find companies with pending W-4 reviews") do
      CompanyModuleSwitch.open.where(key: W4PaperEntryService::KEY,
        company_id: EmployeeChangeRequest.w4.pending.select(:company_id)).distinct.pluck(:company_id)
    end
    company_ids.each do |company_id|
      TenantScope.with_company(company_id) do
        company = Company.find(company_id)
        EmployeeChangeRequest.transaction do
          company.lock!
          next unless ModuleSwitch.on?(company, W4PaperEntryService::KEY)

          EmployeeChangeRequest.w4.pending.for_company(company_id).includes(:employee).find_each do |request|
            PortalNotifications.w4_review_due!(request) if request.w4_timing.attention_needed?
          end
        end
      end
    end
  end
end
