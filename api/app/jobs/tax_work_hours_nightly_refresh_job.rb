# frozen_string_literal: true

# Nightly refresh of last month and this month for every organization that
# has chosen its practice company. Does nothing until Cornerstone Tax is
# connected (CORNERSTONE_TAX_API_URL and PAYROLL_WORK_HOURS_SECRET). Uses the
# same reservation as the manual refresh, so the two never run at once.
# Organizations enforced without Firm Operations are skipped. Runs as system:
# that check reads organization_entitlements, an RLS-protected table.
#
# Once everyone has switched to Payroll's own time (p2.07), the range stops
# the day before the last switch date, and an organization with nothing left
# on Tax is skipped. The importer still re-checks switch dates when it saves.
# An organization whose Tax Practice timekeeping master is on (p4.05) keeps
# its hours in Payroll and is skipped too; the importer re-checks that as well.
class TaxWorkHoursNightlyRefreshJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  def perform(today: PayrollBusinessClock.today)
    return unless TaxWorkHours::Configuration.current.connected?

    blocked = PlatformEntitlements::FirmOperations.blocked_organization_ids
    ClientProfitabilitySetting.where.not(practice_company_id: nil).where.not(organization_id: blocked)
                              .includes(:organization, :practice_company).find_each do |setting|
      next if TaxPracticeNativeMaster.enabled?(setting.organization_id)

      range_start = today.prev_month.beginning_of_month
      range_end = TaxWorkHours::LegacyRange.end_for(setting.organization, range_end: today, settings: setting)
      next if range_end < range_start

      import = WorkHourImport.reserve!(organization: setting.organization, trigger: "scheduled",
                                       range_start: range_start, range_end: range_end)
      TaxWorkHours::Importer.call(import)
    rescue WorkHourImport::Busy
      next
    end
  end
end
