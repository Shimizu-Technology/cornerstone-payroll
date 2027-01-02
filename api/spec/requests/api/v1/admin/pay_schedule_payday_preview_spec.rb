# frozen_string_literal: true

require "rails_helper"

# Pay schedule shows the coming paydays before and after a change that isn't
# saved yet. Read only: nothing here saves a schedule.
RSpec.describe "GET /api/v1/admin/pay_schedule_settings/payday_preview", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:path) { "/api/v1/admin/pay_schedule_settings/payday_preview" }
  let(:organization) { create(:organization, name: "Tasa Bookkeeping") }
  let!(:company) { create(:company, organization: organization, name: "Harbor Finch Kitchen", pay_frequency: "biweekly") }
  let!(:admin) { create(:user, role: :admin, organization: organization, company: company, clerk_id: "user_pp_admin") }
  let(:other_firm) { create(:organization, name: "Other Firm") }
  let!(:other_company) { create(:company, organization: other_firm, name: "Other Firm Client") }

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)) { example.run } }

  # Every two weeks from Sun Nov 1, 2026, paid six days after the period ends (Fridays).
  def biweekly!(target = company)
    target.company_pay_schedules.create!(frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 11, 1), pay_date_rule: "days_after_period_end", pay_date_offset_days: 6,
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1))
  end

  # The same pay periods, paid three days after they end (Tuesdays), from Sun Dec 13.
  def change(overrides = {})
    { effective_on: "2026-12-13", frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: "2026-11-01", pay_date_rule: "days_after_period_end", pay_date_offset_days: 3,
      payday_non_business_day_rule: "keep_in_calendar_year" }.merge(overrides)
  end

  def preview(params = change, as: admin, company_id: company.id)
    get path, params: params, headers: bearer(as.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => company_id.to_s, "X-Organization-Id" => as.organization_id.to_s)
  end

  def body_for(params = change)
    preview(params)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  it "lists the coming paydays now and with the change, and saves nothing" do
    biweekly!
    schedules = CompanyPaySchedule.order(:id).map(&:attributes)
    profiles = ClientOperatingProfile.count

    body = body_for

    expect(body["reason"]).to be_nil
    expect(body["current_paydays"].first(2).pluck("end_date", "pay_date")).to eq([ [ "2026-12-26", "2027-01-01" ], [ "2027-01-09", "2027-01-15" ] ])
    expect(body["proposed_paydays"].first(2).pluck("end_date", "pay_date")).to eq([ [ "2026-12-26", "2026-12-29" ], [ "2027-01-09", "2027-01-12" ] ])
    expect(body["proposed_paydays"].size).to eq(6)
    expect(CompanyPaySchedule.order(:id).map(&:attributes)).to eq(schedules)
    expect(ClientOperatingProfile.count).to eq(profiles)
  end

  it "gives the dates the same change makes once it is saved" do
    biweekly!
    proposed = body_for["proposed_paydays"].pluck("start_date", "end_date", "pay_date")

    company.company_pay_schedules.sole.update!(ends_on: Date.new(2026, 12, 12))
    company.company_pay_schedules.create!(change.except(:payday_non_business_day_rule).merge(timezone: "Pacific/Guam"))
    get "/api/v1/admin/pay_schedule_settings/upcoming_paydays", params: { count: 12 },
      headers: bearer(admin.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
        .merge("X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s)
    saved = response.parsed_body.fetch("upcoming_paydays").pluck("start_date", "end_date", "pay_date")
      .select { |start_date, _, _| start_date >= "2026-12-13" }

    expect(saved.first(6)).to eq(proposed)
  end

  it "uses the holiday rule being chosen, not the saved one" do
    biweekly!
    # Paid six days after the period ends, so one payday is Fri Jan 1, 2027.
    kept = body_for(change(pay_date_offset_days: 6, payday_non_business_day_rule: "no_shift"))["proposed_paydays"].first
    moved = body_for(change(pay_date_offset_days: 6, payday_non_business_day_rule: "next_business_day"))["proposed_paydays"].first

    expect(kept["pay_date"]).to eq("2027-01-01")
    expect(moved.values_at("pay_date", "needs_decision")).to satisfy { |pay_date, asks| asks || pay_date == "2027-01-04" }
  end

  it "keeps the pay date of a payroll that was already made" do
    schedule = biweekly!
    create(:pay_period, company: company, company_pay_schedule: schedule, start_date: Date.new(2026, 12, 13), end_date: Date.new(2026, 12, 26),
      pay_date: Date.new(2026, 12, 30))

    body = body_for
    %w[current_paydays proposed_paydays].each do |list|
      expect(body[list].first).to include("pay_date" => "2026-12-30", "payroll_made" => true)
    end
    expect(body["proposed_paydays"].second).to include("pay_date" => "2027-01-12", "payroll_made" => false)
  end

  it "says what is missing instead of guessing at paydays" do
    biweekly!
    body = body_for(change(period_anchor_date: "2026-11-03"))
    expect(body["proposed_paydays"]).to eq([])
    expect(body["reason"]).to include("known period start date")
    expect(body["current_paydays"]).not_to be_empty

    unknown = body_for(change(time_tracking_cutoff_rule: "whenever"))
    expect(unknown["proposed_paydays"]).to eq([])
    expect(unknown["reason"]).to include("last day to send hours")

    manual = body_for(change(period_rule: "manual", pay_date_rule: "manual"))
    expect(manual["proposed_paydays"]).to eq([])
    expect(manual["reason"]).to include("set by hand")
  end

  it "answers for a client with no schedule yet" do
    body = body_for
    expect(body["current_paydays"]).to eq([])
    expect(body["proposed_paydays"]).not_to be_empty
  end

  it "refuses a date or a holiday rule it can't read" do
    [ change(effective_on: ""), change(effective_on: "soon"), change(payday_non_business_day_rule: "whenever") ].each do |params|
      preview(params)
      expect(response).to have_http_status(:unprocessable_entity), response.body
    end
  end

  # The preview is only worth showing if it is what a save does, so these save
  # the same values for real and compare.
  describe "matches the paydays after really saving" do
    let(:boss) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_pp_super") }

    def headers_for(user)
      bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
        .merge("X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s)
    end

    # Time locks two days before payday: not the default of seven.
    def saved_schedule!(attributes = {})
      company.company_pay_schedules.create!({ frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
        period_anchor_date: Date.new(2026, 11, 1), pay_date_rule: "days_after_period_end", pay_date_offset_days: 5,
        time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 2,
        timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1) }.merge(attributes))
    end

    # Weekly, paid on the Saturday a week after the period ends: Dec 26 is the
    # day after Christmas, and Jan 2 has its last business day in 2026.
    def weekly_saturdays(overrides = {})
      { effective_on: "2026-12-13", frequency: "weekly", period_rule: "weekly", period_start_weekday: 0,
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 7,
        time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 2,
        payday_non_business_day_rule: "previous_business_day" }.merge(overrides)
    end

    # Paid on Fridays, one of them New Year's Day.
    def biweekly_fridays(overrides = {})
      change(pay_date_offset_days: 6, time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 2).merge(overrides)
    end

    def expect_same_after_saving(values, as: admin)
      preview(values, as: as)
      expect(response).to have_http_status(:ok), response.body
      proposed = response.parsed_body.fetch("proposed_paydays").pluck("start_date", "end_date", "pay_date")
      expect(proposed).not_to be_empty

      get "/api/v1/admin/pay_schedule_settings", headers: headers_for(as)
      lock_version = response.parsed_body.dig("pay_schedule_settings", "operating_profile_lock_version")
      put "/api/v1/admin/pay_schedule_settings", headers: headers_for(as), as: :json, params: { pay_schedule_settings: {
        effective_on: values[:effective_on], payday_non_business_day_rule: values[:payday_non_business_day_rule],
        operating_profile_lock_version: lock_version,
        pay_schedule: values.except(:effective_on, :payday_non_business_day_rule).merge(timezone: "Pacific/Guam", notes: "Confirmed by the owner"),
        workweek: { starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", notes: "Confirmed by the owner" }
      } }
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/admin/pay_schedule_settings/upcoming_paydays", params: { count: 12 }, headers: headers_for(as)
      saved = response.parsed_body.fetch("upcoming_paydays").pluck("start_date", "end_date", "pay_date")
        .select { |start_date, _, _| start_date >= values[:effective_on] }
      expect(proposed).to eq(saved.first(proposed.size))
      proposed.map(&:last)
    end

    { "no time source" => nil, "a time source" => "custom", "AIRE" => "aire_services" }.each do |label, source_type|
      PaydayRule::RULES.each do |rule|
        it "with #{label}, and #{rule}" do
          saved_schedule!
          create(:time_tracking_source, company: company, source_type: source_type) if source_type
          expect_same_after_saving(weekly_saturdays(payday_non_business_day_rule: rule))
        end

        it "with #{label}, and #{rule}, over a New Year's Day payday" do
          saved_schedule!
          create(:time_tracking_source, company: company, source_type: source_type) if source_type
          expect_same_after_saving(biweekly_fridays(payday_non_business_day_rule: rule))
        end
      end
    end

    it "moves a Saturday payday back when the typed cutoff leaves room, and not when it doesn't" do
      saved_schedule!
      create(:time_tracking_source, company: company, source_type: "custom")

      expect(body_for(weekly_saturdays)["proposed_paydays"].pluck("pay_date").third).to eq("2027-01-08")
      expect(body_for(weekly_saturdays(time_tracking_cutoff_days: 6))["proposed_paydays"].third)
        .to include("pay_date" => "2027-01-09", "needs_decision" => true)
      expect(expect_same_after_saving(weekly_saturdays(time_tracking_cutoff_days: 6)).third).to eq("2027-01-09")
    end

    it "uses the saved cutoff when none is sent" do
      saved_schedule!
      create(:time_tracking_source, company: company, source_type: "custom")
      unsent = weekly_saturdays.except(:time_tracking_cutoff_rule, :time_tracking_cutoff_days)
      expect(body_for(unsent)["proposed_paydays"]).to eq(body_for(weekly_saturdays)["proposed_paydays"])
    end

    it "with an approved payday more than seven days out, with and without an end date" do
      saved_schedule!
      create(:time_tracking_source, company: company, source_type: "custom")
      # Paid nine days after the period ends: Mondays, one of them a bank holiday.
      late = weekly_saturdays(pay_date_offset_days: 9, payday_exception_reason: "Funding arrives late", payday_exception_ends_on: "2027-01-09")
      expect(expect_same_after_saving(late, as: boss)).to include("2027-01-15")
    end

    it "with the exception the client already has" do
      saved_schedule!(pay_date_offset_days: 9, payday_exception_reason: "Funding arrives late", confirmation_status: "confirmed",
        confirmed_by: boss, confirmed_at: Time.current, notes: "Confirmed by the owner")
      values = weekly_saturdays(pay_date_offset_days: 10, payday_exception_reason: "Funding arrives late", payday_exception_ends_on: "")
      without_reason = values.except(:payday_exception_reason, :payday_exception_ends_on)

      preview(without_reason, as: boss)
      dates = response.parsed_body.fetch("proposed_paydays").pluck("pay_date")
      expect(expect_same_after_saving(values, as: boss)).to eq(dates)
    end

    it "shows the paydays of a late schedule before its reason is typed" do
      saved_schedule!
      preview(weekly_saturdays(pay_date_offset_days: 9, payday_exception_ends_on: ""), as: boss)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["proposed_paydays"].size).to eq(6)
    end
  end

  describe "a number of days it can't use" do
    def refusal(params, as: admin)
      preview(params, as: as)
      expect(response).to have_http_status(:unprocessable_entity), "#{params}: #{response.status} #{response.body}"
      expect(response.parsed_body).not_to have_key("proposed_paydays")
      response.parsed_body.values_at("field", "error")
    end

    before { biweekly! }

    it "names the box and the numbers that work" do
      [ -1, 8, 31, 400, "abc", "3.5", "3 days", "1e1" ].each do |days|
        expect(refusal(change(pay_date_offset_days: days)))
          .to eq([ "pay_date_offset_days", "Enter a whole number of days from 0 to 7." ]), days.inspect
      end
      [ "", " " ].each do |days|
        expect(refusal(change(pay_date_offset_days: days)))
          .to eq([ "pay_date_offset_days", "Enter how many days after the pay period ends people are paid." ])
      end
      expect(refusal(change.except(:pay_date_offset_days)).first).to eq("pay_date_offset_days")
    end

    it "takes zero and the limit" do
      [ 0, 7, "7" ].each { |days| expect(body_for(change(pay_date_offset_days: days))["proposed_paydays"]).not_to be_empty }
    end

    it "goes by what this person may save, and by what AIRE needs" do
      boss = create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_pp_super")
      preview(change(pay_date_offset_days: 31), as: boss)
      expect(response).to have_http_status(:ok), response.body
      expect(refusal(change(pay_date_offset_days: 32), as: boss).last).to eq("Enter a whole number of days from 0 to 31.")

      create(:time_tracking_source, company: company, source_type: "aire_services")
      expect(refusal(change(pay_date_offset_days: 1)).last).to eq("Enter a whole number of days from 2 to 7.")
    end

    it "checks the cutoff and the exception's end date the same way" do
      [ "", "-1", "32", "soon" ].each do |days|
        expect(refusal(change(time_tracking_cutoff_days: days)))
          .to eq([ "time_tracking_cutoff_days", "Enter a whole number of days from 0 to 31." ])
      end

      boss = create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_pp_super")
      late = change(pay_date_offset_days: 9)
      expect(refusal(late.merge(payday_exception_ends_on: "soon"), as: boss))
        .to eq([ "payday_exception_ends_on", "Enter a valid date, or leave it blank." ])
      expect(refusal(late.merge(payday_exception_ends_on: "2026-12-01"), as: boss))
        .to eq([ "payday_exception_ends_on", "Choose a date on or after the day this schedule starts." ])
    end

    it "doesn't ask for days when pay dates are set by hand" do
      expect(body_for(change(pay_date_rule: "manual", pay_date_offset_days: ""))["reason"]).to include("set by hand")
    end
  end

  describe "who can read it" do
    before do
      biweekly!
      biweekly!(other_company)
    end

    it "never answers for another firm's client" do
      preview(company_id: other_company.id)
      expect(response.status).to be_in([ 403, 404 ]), response.body
      expect(response.body).not_to include("paydays")
    end

    it "never answers for a client of this firm the staff member isn't assigned to" do
      second = create(:company, organization: organization, name: "Harbor Finch Market")
      accountant = create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_pp_assigned")
      create(:company_assignment, user: accountant, company: company)
      preview(as: accountant, company_id: second.id)
      expect(response.status).to be_in([ 403, 404 ]), response.body
    end

    it "refuses a view-only client, a client manager and an employee" do
      viewer = create(:user, :with_client_assignment, role: :client, client_access_level: "viewer", organization: organization,
        company: company, clerk_id: "user_pp_viewer")
      manager = create(:user, :with_client_assignment, role: :client, client_access_level: "manager", organization: organization,
        company: company, clerk_id: "user_pp_manager")
      employee = create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_pp_employee")
      [ viewer, manager, employee ].each do |caller|
        preview(as: caller)
        expect(response).to have_http_status(:forbidden), "#{caller.role}/#{caller.client_access_level}: #{response.status} #{response.body}"
        expect(response.body).not_to include("current_paydays")
      end
    end
  end
end
