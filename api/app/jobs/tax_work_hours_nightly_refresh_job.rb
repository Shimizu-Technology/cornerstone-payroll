# frozen_string_literal: true

# Nightly refresh of last month and this month for every organization that
# has chosen its practice company. Does nothing until Cornerstone Tax is
# connected (CORNERSTONE_TAX_API_URL and PAYROLL_WORK_HOURS_SECRET). Uses the
# same reservation as the manual refresh, so the two never run at once.
# Organizations enforced without Firm Operations are skipped. Runs as system:
# that check reads organization_entitlements, an RLS-protected table.
class TaxWorkHoursNightlyRefreshJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  def perform(today: PayrollBusinessClock.today)
    return unless TaxWorkHours::Configuration.current.connected?

    blocked = PlatformEntitlements::FirmOperations.blocked_organization_ids
    ClientProfitabilitySetting.where.not(practice_company_id: nil).where.not(organization_id: blocked)
                              .includes(:organization).find_each do |setting|
      import = WorkHourImport.reserve!(organization: setting.organization, trigger: "scheduled",
                                       range_start: today.prev_month.beginning_of_month, range_end: today)
      TaxWorkHours::Importer.call(import)
    rescue WorkHourImport::Busy
      next
    end
  end
end
