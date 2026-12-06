# frozen_string_literal: true

# Refreshes the client, category and task choices Cornerstone Tax maintains
# (Timekeeping::PracticeChoices::Sync) for every company that has refreshed
# once and still has Phone clock on, so nothing syncs for a company until an
# administrator has chosen to. No-op until Cornerstone Tax is connected. An
# administrator's refresh button runs the same sync on demand.
class TimekeepingPracticeChoicesRefreshJob < ApplicationJob
  queue_as :default

  def perform
    return unless TaxWorkHours::Configuration.current.connected?

    scheduled_company_ids.each do |id|
      scoped(id) do
        company = Company.find_by(id: id)
        next unless company && ModuleSwitch.on?(company, Timekeeping::PracticeChoices::SWITCH_KEY)

        Timekeeping::PracticeChoices::Sync.new(company: company).call
      end
    rescue TaxWorkHours::Error => error
      # Recorded on the company's refresh status for the staff console.
      Rails.logger.warn("[PracticeChoices] company=#{id} #{error.code}")
    end
  end

  private

  def scoped(company_id, &block)
    return yield if TenantScope.current&.mode == "system"

    TenantScope.with_company(company_id, &block)
  end

  def scheduled_company_ids
    TenantScope.as_system(reason: "Find companies that keep practice choices in step with Cornerstone Tax") do
      TimekeepingPracticeChoiceSync.where(source_instance: Timekeeping::PracticeChoices::SOURCE).order(:company_id).pluck(:company_id)
    end
  end
end
