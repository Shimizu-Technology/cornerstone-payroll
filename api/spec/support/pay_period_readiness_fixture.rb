# frozen_string_literal: true

# A client on the fixed 15th/month-end schedule, connected to AIRE. The Nov 1-15
# run pays Nov 30, so Nov 16-30 locks Dec 7 at 5:00 PM Guam (seven days after
# that payday) and pays Dec 15. Warnings for it start Dec 2 at 5:00 PM.
RSpec.shared_context "pay period readiness fixture" do
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org, pay_frequency: "semimonthly", name: "Coral Reef Cleaning") }
  let(:owner) { create(:user, company: company, organization: org, role: "org_admin") }
  let!(:source) do
    create(:time_tracking_source, company: company, source_type: "aire_services", name: "AIRE time tracking",
      cutoff_enforcement_starts_on: Date.new(2026, 10, 16))
  end
  let!(:schedule) do
    persist_legacy_configuration(CompanyPaySchedule,
      company: company, frequency: "semimonthly", period_rule: "semimonthly",
      pay_date_rule: "semimonthly_15th_and_month_end", time_tracking_cutoff_rule: "after_previous_regular_payday",
      time_tracking_cutoff_days: 7, payroll_cutoff_at_minutes: 1020, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: owner,
      confirmed_at: Time.current, effective_on: Date.new(2026, 1, 1), notes: "Confirmed semimonthly calendar"
    )
  end
  let!(:workweek) do
    CompanyWorkweek.create!(
      company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: owner,
      confirmed_at: Time.current, effective_on: Date.new(2026, 1, 1), notes: "Confirmed Sunday workweek"
    )
  end
  let!(:first_half) { regular_run(Date.new(2026, 11, 1), Date.new(2026, 11, 15), Date.new(2026, 11, 30), status: "committed") }
  let(:cutoff) { guam.local(2026, 12, 7, 17) }

  def regular_run(start_date, end_date, pay_date, status: "draft")
    create(:pay_period, company: company, company_pay_schedule: schedule, company_workweek: workweek,
      start_date: start_date, end_date: end_date, pay_date: pay_date, status: status,
      committed_at: (Time.current if status == "committed"))
  end

  def second_half_run(status: "draft")
    regular_run(Date.new(2026, 11, 16), Date.new(2026, 11, 30), Date.new(2026, 12, 15), status: status)
  end

  def publish!(pay_period)
    calendar = create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: pay_period)
    create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar)
  end
end
