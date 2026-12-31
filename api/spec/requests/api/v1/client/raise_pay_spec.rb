# frozen_string_literal: true

require "rails_helper"

# The Raises list on the payroll files page shows what each person is paid now,
# so the person list sends it for a payday the client can send files for.
RSpec.describe "What a person is paid now, for the Raises list", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:client) { create(:user, company: company, organization: org, role: "client", created_at: 1.year.ago) }
  let!(:hourly) { create(:employee, company: company, first_name: "Avery", last_name: "Sample", pay_rate: 15) }
  let!(:salaried) { create(:employee, :salary, company: company, first_name: "Blake", last_name: "Sample", pay_rate: 52_000) }
  let!(:owner) { create(:employee, :salary, company: company, first_name: "Jordan", last_name: "Owner", salary_type: "variable", pay_rate: 0) }
  let!(:schedule) { manual_biweekly_schedule!(company) }
  let!(:run) { create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20)) }

  before do
    travel_to Time.zone.parse("2026-11-17 02:00:00 UTC")
    create(:company_assignment, user: client, company: company)
    as(client)
  end
  after { travel_back }

  def as(user, target = company)
    stub_portal_user(Api::V1::Client::EmployeesController, user, target)
  end

  def people(**params)
    get "/api/v1/client/employees", params: { per_page: 100 }.merge(params)
    response.parsed_body["data"].to_a.index_by { |row| row["id"] }
  end

  it "says the amount and what it's for, and nothing for pay set each payday" do
    rows = people(rates_on: "2026-11-15")
    expect(response).to have_http_status(:ok), response.body
    expect(rows.transform_values { |row| row["raise_pay_now"] }).to eq(
      hourly.id => { "amount" => "15.00", "unit" => "hourly", "per" => "hour" },
      salaried.id => { "amount" => "52000.00", "unit" => "salary", "per" => "year" },
      owner.id => nil
    )
  end

  it "is only sent for a payday's files" do
    expect(people.values).to all(satisfy { |row| !row.key?("raise_pay_now") })
  end

  it "is closed to view-only clients, employees and other companies" do
    viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer")
    create(:company_assignment, user: viewer, company: company)
    as(viewer)
    expect(people(rates_on: "2026-11-15")).to be_empty
    expect(response).to have_http_status(:forbidden)

    as(create(:user, company: company, organization: org, role: "employee"))
    expect(people(rates_on: "2026-11-15")).to be_empty
    expect(response).to have_http_status(:forbidden)

    # Another company's client can't reach this payday or these people.
    other = create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ])
    outsider = create(:user, company: other, organization: org, role: "client")
    create(:company_assignment, user: outsider, company: other)
    as(outsider, other)
    expect(people(rates_on: "2026-11-15").keys).not_to include(hourly.id, salaried.id, owner.id)
  end
end
