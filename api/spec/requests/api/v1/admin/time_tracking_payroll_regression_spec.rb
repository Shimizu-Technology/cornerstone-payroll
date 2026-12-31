# frozen_string_literal: true

require "rails_helper"

# A client whose hours come from connected time tracking and that has none of
# the client-file setup: import, review, calculate, approve and commit must
# total exactly as they did before "payroll from the client's files". This
# file runs unchanged on main and on the branch. Synthetic people only.
RSpec.describe "Time-tracking payroll, unchanged by payroll from client files", type: :request do
  let(:company) { create(:company) }
  let(:actor) { create(:user, role: "org_admin", company: company, organization: company.organization) }
  let(:period) { create(:pay_period, company: company) }
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services") }
  let(:workweek) do
    company.company_workweeks.create!(starts_on_weekday: period.start_date.wday, effective_on: period.start_date, starts_at_minutes: 0,
      source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current,
      notes: "Synthetic workweek")
  end
  let!(:hourly) do
    [ [ "Rowan", "Alder", 14.25 ], [ "Sage", "Birch", 16.5 ], [ "Kai", "Cedar", 21 ] ].map do |first, last, rate|
      create(:employee, company: company, first_name: first, last_name: last, pay_rate: rate)
    end
  end
  # Paid on salary every run; the first calculation adds her, as on main.
  let!(:salaried) do
    create(:employee, :salary, company: company, first_name: "Wren", last_name: "Dogwood", salary_type: "annual", pay_rate: 46_800)
  end
  let(:hours) { [ [ 80, 3.5 ], [ 72.25, 0 ], [ 64, 6 ] ] }

  before do
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(actor.id)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: period.pay_date.year)
    single = create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    # IRS Publication 15-T (2026), annual standard table, single, Worksheet 1A.
    [ [ 0, 7500, 0 ], [ 7500, 19900, 0.10 ], [ 19900, 57900, 0.12 ], [ 57900, 113200, 0.22 ],
      [ 113200, 209275, 0.24 ], [ 209275, 263725, 0.32 ], [ 263725, 648100, 0.35 ], [ 648100, nil, 0.37 ] ].each_with_index do |(min, max, rate), index|
      create(:tax_bracket, filing_status_config: single, bracket_order: index + 1, min_income: min, max_income: max, rate: rate)
    end
  end

  def show
    get "/api/v1/admin/pay_periods/#{period.id}"
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("pay_period")
  end

  # Nothing new to answer: no missing people, no outstanding entries.
  def expect_nothing_missing(json)
    entries = json.fetch("expected_entries")
    expect(entries.fetch("missing_regulars")).to eq([])
    expect(entries.fetch("outstanding")).to eq([])
  end

  def snapshot
    period.payroll_items.reload.includes(:employee).sort_by { |item| item.employee.last_name }.map do |item|
      [ item.employee.full_name, item.employment_type, item.hours_worked.to_s, item.overtime_hours.to_s, item.gross_pay.to_s,
        item.withholding_tax.to_s, item.social_security_tax.to_s, item.medicare_tax.to_s,
        item.employer_social_security_tax.to_s, item.employer_medicare_tax.to_s, item.net_pay.to_s ]
    end
  end

  def time_import
    create(:time_tracking_import, pay_period: period, time_tracking_source: source, processed_payload: {
      schema_version: "1.0", validation_version: "time_summary_v1",
      start_date: period.start_date.iso8601, end_date: period.end_date.iso8601, legal_workweek: {
        company_workweek_id: workweek.id, starts_on_weekday: workweek.starts_on_weekday,
        starts_at_minutes: workweek.starts_at_minutes, timezone: workweek.timezone
      },
      rows: hourly.zip(hours).each_with_index.map do |(person, (regular, overtime)), index|
        { source_user_id: "tt-#{index}", source_display_name: person.full_name, employee_id: person.id,
          regular_hours: regular, overtime_hours: overtime }
      end
    })
  end

  def apply_time(import)
    post "/api/v1/admin/pay_periods/#{period.id}/apply_time_tracking_import", params: { import_id: import.id,
      mappings: hourly.each_with_index.map { |person, index| { source_user_id: "tt-#{index}", employee_id: person.id, include: true } } }, as: :json
  end

  it "waits for a raise on the client's files" do
    import = time_import
    files = client_asks_for_raise!(period, hourly.first, sender: create(:user, company: company, role: "client"))
    apply_time(import)
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.body).to include(PayrollSubmissionHelpers::RAISE_STILL_WAITING)
    expect(period.payroll_items).to be_empty
    decline_client_raise!(files, actor: create(:user, company: company, role: "manager"))
    apply_time(import)
    expect(response).to have_http_status(:ok), response.body
  end

  it "imports, calculates, approves and commits with the same people, hours, money and statuses" do
    import = time_import
    apply_time(import)
    expect(response).to have_http_status(:ok), response.body
    imported = show
    expect(imported["status"]).to eq("draft")
    expect_nothing_missing(imported)

    # What the worksheet's Calculate sends: the default roster plus saved rows.
    roster = (Array(imported["default_employee_ids"]) + period.payroll_items.pluck(:employee_id)).uniq
    post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: { employee_ids: roster }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("results", "errors")).to eq([])
    calculated = show
    expect(calculated["status"]).to eq("calculated")
    expect_nothing_missing(calculated)

    # Captured on main fa96574e6f; this file must pass there and here.
    expected = [
      [ "Rowan Alder", "hourly", "80.0", "3.5", "1214.81", "61.93", "75.32", "17.61", "75.32", "17.61", "1059.95" ],
      [ "Sage Birch", "hourly", "72.25", "0.0", "1192.13", "59.21", "73.91", "17.29", "73.91", "17.29", "1041.72" ],
      [ "Kai Cedar", "hourly", "64.0", "6.0", "1533.0", "100.11", "95.05", "22.23", "95.05", "22.23", "1315.61" ],
      [ "Wren Dogwood", "salary", "0.0", "0.0", "1800.0", "132.15", "111.6", "26.1", "111.6", "26.1", "1530.15" ]
    ]
    expect(snapshot).to eq(expected)

    post "/api/v1/admin/pay_periods/#{period.id}/approve", as: :json
    expect(response).to have_http_status(:ok), response.body
    approved = show
    expect(approved["status"]).to eq("approved")
    expect_nothing_missing(approved)

    post "/api/v1/admin/pay_periods/#{period.id}/commit", as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(period.reload.status).to eq("committed")
    expect(import.reload.status).to eq("applied")
    expect(snapshot).to eq(expected)
  end
end
