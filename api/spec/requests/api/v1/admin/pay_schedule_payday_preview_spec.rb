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
    expect(body["current_paydays"].first(2).pluck("end_date", "pay_date")).to eq([ [ "2026-12-26", "2026-12-31" ], [ "2027-01-09", "2027-01-15" ] ])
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
