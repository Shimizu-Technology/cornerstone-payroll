# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Payday rule on pay period create and edit", type: :request do
  def d(value) = Date.iso8601(value)

  let!(:company) { create(:company, pay_frequency: "biweekly") }
  let!(:admin_user) { create(:user, company: company, role: "admin") }
  # Spike's shape: Sunday–Saturday periods paid the next Friday.
  let!(:schedule) do
    create(:company_pay_schedule, company: company, frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: d("2026-12-13"), pay_date_offset_days: 6, effective_on: d("2026-01-01"))
  end

  def choose_rule(rule)
    attributes = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: d("2020-01-01"))
    attributes[:options] = attributes.fetch(:options).merge("payday" => { "non_business_day_rule" => rule })
    ClientOperatingProfile.create!(attributes)
  end

  before do
    [ Api::V1::Admin::PayPeriodsController, Api::V1::Admin::PayScheduleSettingsController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_company).and_return(company)
      allow_any_instance_of(controller).to receive(:current_user).and_return(admin_user)
    end
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(admin_user.id)
  end

  let(:spike_period) { { start_date: "2026-12-13", end_date: "2026-12-26" } }

  it "proposes Thu Dec 31, 2026 for Spike's Jan 1 payday and flags 27 pay dates in 2026" do
    choose_rule("keep_in_calendar_year")
    get "/api/v1/admin/pay_schedule_settings/payday_proposal", params: spike_period

    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body.fetch("payday_decision")).to include("scheduled_on" => "2027-01-01", "pay_on" => "2026-12-31",
      "status" => "needs_decision", "requires_confirmation" => true, "year_change" => true)
    expect(body.fetch("pay_count")).to include("year" => 2026, "count" => 27, "expected_count" => 26)
    expect(body.dig("pay_count", "flags", 0, "salary_choice")).to include("divide by 27")
  end

  it "refuses the year change until staff confirm it, then records and audits it" do
    choose_rule("keep_in_calendar_year")

    expect {
      post "/api/v1/admin/pay_periods", params: { pay_period: spike_period.merge(pay_date: "2026-12-31") }
    }.not_to change(PayPeriod, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Confirm the year change", "2026 wages")
    expect(response.parsed_body.dig("payday_decision", "pay_on")).to eq("2026-12-31")

    post "/api/v1/admin/pay_periods", params: { pay_period: spike_period.merge(pay_date: "2026-12-31"), confirm_pay_date: true }
    expect(response).to have_http_status(:created)
    json = response.parsed_body.fetch("pay_period")
    expect(json).to include("pay_date" => "2026-12-31", "scheduled_pay_date" => "2027-01-01")
    expect(json.fetch("pay_date_shift_reason")).to include("New Year's Day", "Confirmed by staff.")

    # The confirmation adds an audit entry; the normal create audit still runs.
    expect(AuditLog.where(action: "pay_periods#create", record_id: json.fetch("id"))).to exist
    audit = AuditLog.find_by!(action: "pay_date_confirmed", record_id: json.fetch("id"))
    expect(audit.user_id).to eq(admin_user.id)
    expect(audit.metadata).to include("scheduled_pay_date" => "2027-01-01", "chosen_pay_date" => "2026-12-31",
      "year_change" => true, "rule" => "keep_in_calendar_year", "projected_pay_counts" => { "2027" => 26, "2026" => 27 })
  end

  it "requires confirmation for any pay date on a period the rule couldn't settle, such as the late Jan 4" do
    choose_rule("keep_in_calendar_year")
    post "/api/v1/admin/pay_periods", params: { pay_period: spike_period.merge(pay_date: "2027-01-04") }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Confirm this pay date")

    post "/api/v1/admin/pay_periods", params: { pay_period: spike_period.merge(pay_date: "2027-01-04"), confirm_pay_date: true }
    expect(response).to have_http_status(:created)
    expect(AuditLog.find_by!(action: "pay_date_confirmed", record_id: response.parsed_body.dig("pay_period", "id")).metadata)
      .to include("chosen_pay_date" => "2027-01-04", "year_change" => false, "rule_status" => "needs_decision")
  end

  it "checks the pay date when a draft becomes a regular run without date changes" do
    period = PayPeriod.create!(company: company, start_date: d("2026-12-13"), end_date: d("2026-12-26"), pay_date: d("2026-12-31"),
      run_purpose: "bonus", includes_base_salary: false, includes_recurring_items: false)
    patch "/api/v1/admin/pay_periods/#{period.id}", params: { pay_period: { run_purpose: "regular" } }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Confirm the year change")
  end

  it "requires confirmation for any pay date in another year than the scheduled one, even without a rule" do
    company.update!(payday_rule_baseline: "no_shift")
    post "/api/v1/admin/pay_periods", params: { pay_period: spike_period.merge(pay_date: "2026-12-30") }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Confirm the year change")
  end

  it "keeps today's behavior for a company that predates the rule: the scheduled Jan 1 needs no confirmation" do
    company.update!(payday_rule_baseline: "no_shift")
    post "/api/v1/admin/pay_periods", params: { pay_period: spike_period.merge(pay_date: "2027-01-01") }
    expect(response).to have_http_status(:created)
    json = response.parsed_body.fetch("pay_period")
    expect(json).to include("pay_date" => "2027-01-01", "scheduled_pay_date" => "2027-01-01", "pay_date_shift_reason" => nil)
  end

  it "records the reason when staff accept a rule shift on an edit" do
    choose_rule("keep_in_calendar_year")
    period = PayPeriod.create!(company: company, start_date: d("2026-06-14"), end_date: d("2026-06-27"), pay_date: d("2026-07-03"))
    expect(period.scheduled_pay_date).to be_nil

    patch "/api/v1/admin/pay_periods/#{period.id}", params: { pay_period: { pay_date: "2026-07-02" } }
    expect(response).to have_http_status(:ok)
    expect(period.reload).to have_attributes(pay_date: d("2026-07-02"), scheduled_pay_date: d("2026-07-03"))
    expect(period.pay_date_shift_reason).to include("Independence Day", "previous business day")
  end

  it "never moves existing pay periods when the rule changes" do
    committed = PayPeriod.create!(company: company, start_date: d("2026-12-13"), end_date: d("2026-12-26"), pay_date: d("2027-01-01"))
    committed.update_columns(status: "committed")
    draft = PayPeriod.create!(company: company, start_date: d("2026-06-14"), end_date: d("2026-06-27"), pay_date: d("2026-07-03"))
    before = PayPeriod.order(:id).pluck(:id, :pay_date, :scheduled_pay_date, :pay_date_shift_reason)

    choose_rule("keep_in_calendar_year")
    get "/api/v1/admin/pay_schedule_settings/payday_calendar", params: { year: 2027 }
    expect(response).to have_http_status(:ok)
    patch "/api/v1/admin/pay_periods/#{draft.id}", params: { pay_period: { notes: "Unrelated edit" } }
    expect(response).to have_http_status(:ok)

    expect(PayPeriod.order(:id).pluck(:id, :pay_date, :scheduled_pay_date, :pay_date_shift_reason)).to eq(before)
    # The stored Jan 1 date still satisfies the time-tracking contract's
    # schedule check after the company adopts a shifting rule.
    expect(PaydayRule.pay_date_follows_schedule?(schedule, committed.end_date, committed.pay_date, pay_period: committed)).to be(true)
  end

  it "returns the year's calendar with reasons and the 27-check flag" do
    choose_rule("keep_in_calendar_year")
    get "/api/v1/admin/pay_schedule_settings/payday_calendar", params: { year: 2026 }

    calendar = response.parsed_body.fetch("payday_calendar")
    expect(calendar).to include("year" => 2026, "count" => 27, "rule" => "keep_in_calendar_year", "calendar" => "fed_and_guam")
    july = calendar.fetch("pay_dates").find { |row| row["scheduled_on"] == "2026-07-03" }
    expect(july).to include("pay_on" => "2026-07-02", "status" => "shifted")
    expect(calendar.fetch("flags").sole).to include("code" => "extra_payday", "count" => 27)
  end

  it "clears a recorded rule shift when a committed pay date is corrected" do
    period = PayPeriod.create!(company: company, start_date: d("2026-06-14"), end_date: d("2026-06-27"), pay_date: d("2026-07-02"))
    period.update_columns(status: "committed", scheduled_pay_date: d("2026-07-03"), pay_date_shift_reason: "Moved.")
    PayPeriodPayDateCorrectionService.call(pay_period: period, new_pay_date: d("2026-07-01"), reason: "Clerical", actor: admin_user)
    expect(period.reload).to have_attributes(pay_date: d("2026-07-01"), pay_date_shift_reason: nil)
    expect(PaydayRule.pay_date_follows_schedule?(schedule, period.end_date, period.pay_date, pay_period: period)).to be(false)
  end

  it "defaults the payday calendar to this year" do
    get "/api/v1/admin/pay_schedule_settings/payday_calendar"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("payday_calendar", "year")).to eq(PayrollBusinessClock.today.year)
  end

  it "shows the company's payday rule on the pay schedule settings" do
    get "/api/v1/admin/pay_schedule_settings"
    expect(response.parsed_body.dig("pay_schedule_settings", "payday_rule")).to include("rule" => "keep_in_calendar_year", "calendar" => "fed_and_guam")
    company.update!(payday_rule_baseline: "no_shift")
    get "/api/v1/admin/pay_schedule_settings"
    expect(response.parsed_body.dig("pay_schedule_settings", "payday_rule")).to include("rule" => "no_shift")
  end
end
