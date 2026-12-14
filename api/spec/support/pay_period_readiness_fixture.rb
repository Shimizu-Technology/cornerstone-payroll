# frozen_string_literal: true

# A client on the fixed 15th/month-end schedule, connected to AIRE. The Nov 1-15
# run pays Nov 30, so Nov 16-30 locks Dec 7 at 5:00 PM Guam (seven days after
# that payday) and pays Dec 15. Warnings for it start Dec 2 at 5:00 PM.
RSpec.shared_context "pay period readiness fixture" do
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:org) { create(:organization) }
  let(:owner) { create(:user, company: create(:company, organization: org), organization: org, role: "org_admin") }
  let(:company) { connected_client("Coral Reef Cleaning") }
  let(:source) { company.time_tracking_sources.sole }
  let(:schedule) { company.company_pay_schedules.sole }
  let(:workweek) { CompanyWorkweek.find_by!(company: company) }
  let(:first_half) { company.pay_periods.find_by!(start_date: Date.new(2026, 11, 1)) }
  let(:cutoff) { guam.local(2026, 12, 7, 17) }

  # A connected AIRE client with the Oct 16-31 and Nov 1-15 runs committed.
  # The source is created first, as in production, so no history approval is
  # required.
  def connected_client(name, organization: org)
    client = create(:company, organization: organization, pay_frequency: "semimonthly", name: name)
    create(:time_tracking_source, company: client, source_type: "aire_services", name: "AIRE time tracking",
      cutoff_enforcement_starts_on: Date.new(2026, 10, 16))
    client_schedule = confirmed_schedule(client, pay_date_rule: "semimonthly_15th_and_month_end",
      time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 7)
    client_workweek = CompanyWorkweek.create!(
      company: client, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: owner,
      confirmed_at: Time.current, effective_on: Date.new(2026, 1, 1), notes: "Confirmed Sunday workweek"
    )
    run_for(client, client_schedule, client_workweek, Date.new(2026, 10, 16), Date.new(2026, 10, 31), Date.new(2026, 11, 15), status: "committed")
    run_for(client, client_schedule, client_workweek, Date.new(2026, 11, 1), Date.new(2026, 11, 15), Date.new(2026, 11, 30), status: "committed")
    client
  end

  def confirmed_schedule(client, **attributes)
    persist_legacy_configuration(CompanyPaySchedule, **{
      company: client, frequency: "semimonthly", period_rule: "semimonthly", payroll_cutoff_at_minutes: 1020,
      timezone: "Pacific/Guam", source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: owner,
      confirmed_at: Time.current, effective_on: Date.new(2026, 1, 1), notes: "Confirmed pay schedule"
    }.merge(attributes))
  end

  def run_for(client, client_schedule, client_workweek, start_date, end_date, pay_date, status: "draft")
    create(:pay_period, company: client, company_pay_schedule: client_schedule, company_workweek: client_workweek,
      start_date: start_date, end_date: end_date, pay_date: pay_date, status: status,
      committed_at: (Time.current if status == "committed"))
  end

  # Retired history: the run's status as staff see it after a history import
  # replaced it (pay_periods_history_retirement needs the batch).
  def retire!(pay_period)
    batch = create(:historical_import_batch, company: pay_period.company, status: "locked", locked_at: Time.current)
    pay_period.update_columns(status: "retired_history", retired_to_historical_import_batch_id: batch.id)
    pay_period
  end

  def second_half_run(client = company, status: "draft", pay_date: Date.new(2026, 12, 15))
    run_for(client, client.company_pay_schedules.sole, CompanyWorkweek.find_by!(company: client),
      Date.new(2026, 11, 16), Date.new(2026, 11, 30), pay_date, status: status)
  end

  # delivery: pending, delivered, rejected (AIRE answered 422), retrying (a
  # 503 with a retry scheduled) or unconfirmed (a lost response, no retry
  # left before the cutoff, so AIRE may have applied it).
  def publish!(pay_period, delivery: "delivered")
    calendar = create(:aire_payroll_calendar_period, company: pay_period.company,
      time_tracking_source: pay_period.company.time_tracking_sources.sole, pay_period: pay_period)
    attributes = case delivery
    when "delivered" then { delivery_status: "delivered", delivered_at: Time.current, last_response_status: 200, next_delivery_attempt_at: nil }
    when "rejected"
      { delivery_status: "failed", last_response_status: 422, next_delivery_attempt_at: nil,
        last_error: "TimeTracking::Client::Error: AIRE time tracking: The pay date does not match AIRE's payroll calendar" }
    when "retrying" then { delivery_status: "failed", last_response_status: 503, next_delivery_attempt_at: 10.minutes.from_now, last_error: "Timeout" }
    when "unconfirmed"
      { delivery_status: "failed", last_response_status: nil, next_delivery_attempt_at: nil,
        last_error: "Net::ReadTimeout: Net::ReadTimeout with #<TCPSocket:(closed)>" }
    else { delivery_status: "pending" }
    end
    payload = attributes_for(:aire_payroll_calendar_publication)[:payload].merge("cutoff_at" => cutoff.iso8601)
    create(:aire_payroll_calendar_publication, aire_payroll_calendar_period: calendar, payload: payload, **attributes)
  end
end
