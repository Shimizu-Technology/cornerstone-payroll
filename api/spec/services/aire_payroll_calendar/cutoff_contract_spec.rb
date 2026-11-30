# frozen_string_literal: true

require "rails_helper"

# Pins the publication AIRE receives for an admin lock time. AIRE's suite
# (spec/requests/api/v1/payroll/calendar_cutoff_override_contract_spec.rb)
# replays the same fixture, so keep the two copies identical.
RSpec.describe "AIRE lock-time publication contract" do
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:fixture) { JSON.parse(file_fixture("aire_cutoff_override_publication.json").read) }
  let(:company) { create(:company, pay_frequency: "semimonthly") }
  let(:chels) { create(:user, company: company, organization: company.organization, role: "org_admin", name: "Chels") }
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 10, 16)) }
  let!(:schedule) do
    persist_legacy_configuration(CompanyPaySchedule,
      company: company, frequency: "semimonthly", period_rule: "semimonthly",
      pay_date_rule: "semimonthly_15th_and_month_end", time_tracking_cutoff_rule: "after_previous_regular_payday",
      time_tracking_cutoff_days: 7, payroll_cutoff_at_minutes: 1020, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: chels,
      confirmed_at: Time.current, effective_on: Date.new(2026, 1, 1), notes: "Confirmed"
    )
  end
  let!(:workweek) do
    CompanyWorkweek.create!(
      company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: chels,
      confirmed_at: Time.current, effective_on: Date.new(2026, 1, 1), notes: "Confirmed"
    )
  end
  let!(:previous_regular) do
    create(:pay_period, company: company, company_pay_schedule: schedule, company_workweek: workweek,
      start_date: Date.new(2026, 10, 16), end_date: Date.new(2026, 10, 31), pay_date: Date.new(2026, 11, 15))
  end
  let(:pay_period) do
    create(:pay_period, company: company, company_pay_schedule: schedule, company_workweek: workweek,
      start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 30))
  end

  before do
    travel_to(guam.local(2026, 11, 18, 9))
    allow(AirePayrollCalendarPublication).to receive(:dispatch_one!)
  end
  after { travel_back }

  it "uses the future effective schedule without changing a delivered legacy calendar" do
    publication = AirePayrollCalendar::Publisher.new(pay_period: pay_period, source: source, actor: chels).call.publication
    publication.update_columns(delivery_status: "delivered", delivered_at: Time.current)
    legacy_payload = publication.payload.deep_dup
    schedule_change = {
      company: company, actor: chels,
      schedule_attributes: {
        frequency: "semimonthly", period_rule: "semimonthly",
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 7,
        time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 2,
        timezone: "Pacific/Guam", notes: "Confirmed future dates"
      },
      workweek_attributes: {
        starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", notes: "Confirmed future workweek"
      }
    }
    expect do
      CompanyPayScheduleChangeService.call!(**schedule_change, effective_on: pay_period.end_date)
    end.to raise_error(CompanyPayScheduleChangeService::ChangeError, /after the last published payroll period/)
    expect(schedule.reload.ends_on).to be_nil

    replacement, = CompanyPayScheduleChangeService.call!(**schedule_change, effective_on: pay_period.end_date + 1)
    next_period = create(:pay_period, company: company, start_date: Date.new(2026, 11, 16),
      end_date: Date.new(2026, 11, 30), pay_date: Date.new(2026, 12, 7))
    expect(next_period.company_pay_schedule).to eq(replacement)
    expect(AirePayrollCalendar::Contract.new(next_period, source: source).payload).to include(
      "pay_date" => "2026-12-07", "cutoff_at" => "2026-12-05T17:00:00+10:00"
    )
    expect(pay_period.reload.company_pay_schedule).to eq(schedule)
    expect(publication.reload.payload).to eq(legacy_payload)

    # The previous run used its own fixed payday. Seven days after it would
    # overlap the new payday, so this transition needs a different lock.
    replacement.update!(time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 7)
    expect { AirePayrollCalendar::Contract.new(next_period.reload, source: source).payload }
      .to raise_error(AirePayrollCalendar::Contract::Error) { |error| expect(error.code).to eq("cutoff_after_payday") }
  end


  [
    [ 7, "after_previous_regular_payday", 7 ],
    [ 7, "before_pay_date", 7 ],
    [ 9, "before_pay_date", 9 ]
  ].each do |offset, rule, days|
    it "refuses a lock before all hours are worked (#{offset}-day payday; #{days} days #{rule})" do
      schedule.update!(pay_date_rule: "days_after_period_end", pay_date_offset_days: 7)
      previous_regular.reload.update!(pay_date: previous_regular.end_date + 7)
      previous_regular.update_columns(company_pay_schedule_id: nil)
      if offset > 7
        schedule.update!(pay_date_offset_days: offset, confirmed_by: create(:user, role: "super_admin"),
          payday_exception_reason: "Temporary extension")
      end
      schedule.update!(time_tracking_cutoff_rule: rule, time_tracking_cutoff_days: days)
      period = create(:pay_period, company: company, start_date: Date.new(2026, 11, 1),
        end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 15) + offset)

      expect { AirePayrollCalendar::Contract.new(period, source: source).payload }
        .to raise_error(AirePayrollCalendar::Contract::Error) { |error| expect(error.code).to eq("cutoff_before_period_end") }

      schedule.update!(time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 1)
      expect(AirePayrollCalendar::Contract.new(period.reload, source: source).payload.fetch("cutoff_at"))
        .to eq(guam.local(2026, 11, 15 + offset - 1, 17).iso8601)
    end
  end

  it "publishes exactly the pinned override payload" do
    AirePayrollCalendar::Publisher.new(pay_period: pay_period, source: source, actor: chels).call.publication
      .update_columns(delivery_status: "delivered", delivered_at: Time.current, next_delivery_attempt_at: nil)
    result = AirePayrollCalendar::CutoffChange.new(
      pay_period: pay_period, action: "change", cutoff_at: "2026-11-21T12:00:00+10:00",
      reason: "Thanksgiving payroll run", actor: chels
    ).call

    payload = result.publication.payload
    expected = fixture.deep_merge(
      "publication_id" => result.publication.publication_id,
      "cutoff_override" => { "override_id" => result.override.override_id }
    )
    expect(payload).to eq(expected)
  end

  it "publishes the policy payload shape with only cutoff_source added" do
    payload = AirePayrollCalendar::Publisher.new(pay_period: pay_period, source: source, actor: chels).call.publication.payload

    policy = fixture.except("policy_cutoff_at", "cutoff_override").merge(
      "cutoff_at" => "2026-11-22T17:00:00+10:00", "cutoff_source" => "policy",
      "schedule_version" => 1, "publication_id" => payload.fetch("publication_id")
    )
    expect(payload).to eq(policy)
  end

  it "does not report publications made before cutoff_source existed as needing an update" do
    publication = AirePayrollCalendar::Publisher.new(pay_period: pay_period, source: source, actor: chels).call.publication
    legacy = publication.payload.except("cutoff_source")
    publication.update_columns(payload: legacy, delivery_status: "delivered", delivered_at: Time.current)

    state = AirePayrollCalendar::Presenter.call(pay_period.reload)
    expect(state).to include(needs_revision: false, cutoff_source: "policy")
    expect(AirePayrollCalendar::Publisher.new(pay_period: pay_period, source: source, actor: chels).call.created).to be(false)
  end
end
