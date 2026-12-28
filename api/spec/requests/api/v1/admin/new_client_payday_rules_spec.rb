# frozen_string_literal: true

require "rails_helper"

# The New client payday preview reads the firm's own weekend and holiday rule,
# exactly as the saved client will: for every firm default, every frequency
# the form offers, and a payday on a holiday, a weekend and the year end, the
# three paydays shown equal the saved client's real ones.
RSpec.describe "New client payday preview follows the firm's payday rule", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let!(:organization) { create(:organization, name: "Lantern Payroll Co", client_limit: nil) }
  let!(:home_company) { create(:company, organization: organization, name: "Lantern Office") }
  let!(:owner) { create(:user, organization: organization, company: home_company, role: "org_admin") }

  # first payday, days after the period ends
  SCENARIOS = {
    # Monday Jan 18 2027 is Martin Luther King Jr. Day.
    "a holiday" => {
      today: Time.utc(2026, 12, 28, 2),
      "weekly" => [ "2027-01-18", 5 ], "biweekly" => [ "2027-01-18", 5 ], "semimonthly" => [ "2027-01-18", 3 ]
    },
    # Saturday Mar 20 2027.
    "a weekend" => {
      today: Time.utc(2026, 12, 28, 2),
      "weekly" => [ "2027-03-20", 5 ], "biweekly" => [ "2027-03-20", 5 ], "semimonthly" => [ "2027-03-20", 5 ]
    },
    # Friday Jan 1 2027, New Year's Day: the previous business day is in 2026.
    "the year end" => {
      today: Time.utc(2026, 12, 1, 2),
      "weekly" => [ "2027-01-01", 5 ], "biweekly" => [ "2027-01-01", 5 ], "semimonthly" => [ "2027-01-01", 1 ]
    }
  }.freeze
  FIRM_DEFAULTS = %w[next_business_day previous_business_day no_shift keep_in_calendar_year unset].freeze

  before do
    allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user) { owner }
    allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id) { owner.id }
    allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id) { home_company.id }
  end

  after { travel_back }

  def set_firm_default(rule)
    return if rule == "unset"

    OrganizationConfigDefault.create!(organization: organization, version: 1, effective_on: Date.current,
      options: { PaydayRule::RULE_SETTING => rule }, reason: "Firm standard", changed_by: owner)
  end

  def real_paydays(company)
    schedule = company.company_pay_schedules.sole
    catalog = PayrollSubmissions::Catalog.new(company: company, today: PayrollBusinessClock.today)
    cursor = schedule.effective_on
    Array.new(3) do
      entry = catalog.next_scheduled_entry(on_or_after: cursor)
      cursor = entry.end_date.next_day
      entry.pay_date.iso8601
    end
  end

  FIRM_DEFAULTS.each do |rule|
    SCENARIOS.each do |scenario, setup|
      %w[weekly biweekly semimonthly].each do |frequency|
        it "firm default #{rule}, #{frequency}, first payday on #{scenario}" do
          travel_to setup.fetch(:today)
          set_firm_default(rule)
          first_pay_date, offset = setup.fetch(frequency)
          pay_schedule = { frequency: frequency, first_pay_date: first_pay_date, pay_date_offset_days: offset }

          post "/api/v1/admin/companies/payday_preview", params: { pay_schedule: pay_schedule }
          expect(response).to have_http_status(:ok)
          shown = response.parsed_body.dig("payday_preview", "paydays").pluck("pay_date")

          post "/api/v1/admin/companies", params: { company: { name: "#{rule} #{frequency} #{scenario}" }, pay_schedule: pay_schedule }
          expect(response).to have_http_status(:created)
          company = Company.find(response.parsed_body.dig("company", "id"))

          expect(real_paydays(company)).to eq(shown)
          expect(response.parsed_body.dig("pay_schedule", "paydays").pluck("pay_date")).to eq(shown)
        end
      end
    end
  end

  it "really uses the firm's rule: the same holiday payday moves a different way under each default" do
    travel_to Time.utc(2026, 12, 28, 2)
    weekly = { frequency: "weekly", first_pay_date: "2027-01-18", pay_date_offset_days: 5 }
    first_payday = lambda do |rule|
      firm = create(:organization, client_limit: nil)
      firm_owner = create(:user, organization: firm, company: create(:company, organization: firm), role: "org_admin")
      OrganizationConfigDefault.create!(organization: firm, version: 1, effective_on: Date.current,
        options: { PaydayRule::RULE_SETTING => rule }, reason: "Firm standard", changed_by: firm_owner)
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user) { firm_owner }
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_user_id) { firm_owner.id }
      allow_any_instance_of(Api::V1::Admin::CompaniesController).to receive(:current_company_id) { firm_owner.company_id }
      post "/api/v1/admin/companies/payday_preview", params: { pay_schedule: weekly }
      response.parsed_body.dig("payday_preview", "paydays", 0, "pay_date")
    end

    expect(first_payday.call("next_business_day")).to eq("2027-01-19")
    expect(first_payday.call("previous_business_day")).to eq("2027-01-15")
    expect(first_payday.call("no_shift")).to eq("2027-01-18")
  end

  it "a saved client still resolves its rule the way it did before (by its own id)" do
    travel_to Time.utc(2026, 12, 28, 2)
    set_firm_default("next_business_day")
    company = create(:company, organization: organization, name: "Already Saved Cafe")

    expect(PaydayRule.settings_for(company, on: Date.new(2027, 1, 18)).first).to eq("next_business_day")
    expect(PaydayRule.settings_for(Company.new(organization: organization), on: Date.new(2027, 1, 18)).first).to eq("next_business_day")
    expect(PaydayRule.settings_for(Company.new, on: Date.new(2027, 1, 18)).first).to eq(PaydayRule::DEFAULT_RULE)
  end
end
