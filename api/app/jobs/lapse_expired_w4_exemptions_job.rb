# frozen_string_literal: true

# Daily Guam-time job that lapses expired Form W-4 exempt claims for companies
# with hr.w4_digital enabled (digital W-4 plan, section 4.6).
class LapseExpiredW4ExemptionsJob < ApplicationJob
  queue_as :default
  retry_on StandardError, wait: :polynomially_longer, attempts: 3

  def perform(as_of = nil)
    date = as_of.present? ? Date.iso8601(as_of.to_s) : PayrollBusinessClock.today
    return if W4ExemptLapseService.expired_editions_on(date).empty?

    active_company_ids = TenantScope.as_system(reason: "Discover active hr.w4_digital switches for W-4 exempt lapse") do
      companies = Company.where.not(id: Company.test_workspace.not_demo.select(:id))
      CompanyModuleSwitch.open
        .where(key: W4ExemptLapseService::KEY, company_id: companies.select(:id))
        .distinct
        .order(:company_id)
        .pluck(:company_id)
    end

    failures = active_company_ids.filter_map do |company_id|
      scoped(company_id) do
        Current.with_isolated_actor(AuditActor.system_job(self)) do
          W4ExemptLapseService.run_for_company!(company_id, as_of: date)
        end
      end
      nil
    rescue StandardError => error
      Rails.logger.error("[W4 exempt lapse] company=#{company_id} error=#{error.class}")
      Rails.error.report(error, handled: true, context: { company_id: company_id, as_of: date.iso8601 })
      company_id
    end

    raise "W-4 exempt lapse failed for company IDs: #{failures.join(', ')}" if failures.any?
  end

  private

  def scoped(company_id, &block)
    return yield if TenantScope.current&.mode == "system"

    TenantScope.with_company(company_id, &block)
  end
end
