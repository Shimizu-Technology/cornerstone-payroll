# frozen_string_literal: true

require "rails_helper"

# Time-tracking clients and the fixed-salary rule: nobody new is listed on a
# draft that hasn't been calculated; after calculation a salaried person who
# was left out is listed and blocks approval (leaving them out silently was
# the bug); a $0 salary is never expected. Synthetic people only.
RSpec.describe "Time-tracking payroll: salaried people left out", type: :request do
  let(:company) { create(:company) }
  let(:actor) { create(:user, role: "org_admin", company: company, organization: company.organization) }
  let(:period) { create(:pay_period, company: company) }
  let!(:hourly) { create(:employee, company: company, first_name: "Rowan", last_name: "Alder", pay_rate: 14.25) }
  let!(:salaried) do
    create(:employee, :salary, company: company, first_name: "Wren", last_name: "Dogwood", salary_type: "annual", pay_rate: 46_800)
  end
  let!(:new_hire) do
    create(:employee, :salary, company: company, first_name: "Ash", last_name: "Elm", salary_type: "annual", pay_rate: 52_000,
      hire_date: period.start_date - 30)
  end
  let!(:zero) do
    create(:employee, :salary, company: company, first_name: "Fern", last_name: "Gale", salary_type: "annual", pay_rate: 0,
      hire_date: period.start_date - 30)
  end

  before do
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(actor.id)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: period.pay_date.year)
    single = create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    [ [ 0, 7500, 0 ], [ 7500, 19900, 0.10 ], [ 19900, 57900, 0.12 ], [ 57900, 113200, 0.22 ],
      [ 113200, 209275, 0.24 ], [ 209275, 263725, 0.32 ], [ 263725, 648100, 0.35 ], [ 648100, nil, 0.37 ] ].each_with_index do |(min, max, rate), index|
      create(:tax_bracket, filing_status_config: single, bracket_order: index + 1, min_income: min, max_income: max, rate: rate)
    end
    create(:payroll_item, pay_period: period, employee: hourly, hours_worked: 80, gross_pay: 0)
  end

  def entries
    get "/api/v1/admin/pay_periods/#{period.id}"
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("pay_period", "expected_entries")
  end

  it "lists nobody new before calculation, then lists the salaried person left out and blocks approval" do
    expect(period.calculated_at).to be_nil
    expect(entries.fetch("missing_regulars")).to eq([])
    expect(entries.fetch("outstanding")).to eq([])

    # Calculate without Ash, as when someone unchecks him on the worksheet.
    post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: { employee_ids: [ hourly.id, salaried.id ] }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(period.reload.status).to eq("calculated")
    expect(period.payroll_items.find_by!(employee: salaried).gross_pay).to eq(1800.to_d)
    missing = entries.fetch("missing_regulars")
    expect(missing).to contain_exactly(include("employee_id" => new_hire.id, "salaried" => true, "resolved" => false, "usual_pay" => true))
    expect(missing.pluck("employee_id")).not_to include(zero.id)
    expect(entries.fetch("outstanding")).to eq([ "Ash Elm" ])

    post "/api/v1/admin/pay_periods/#{period.id}/approve", as: :json
    expect(response).not_to have_http_status(:ok)
    expect(period.reload.status).to eq("calculated")

    # Add their usual pay: $52,000 a year is $2,000.00 this payday.
    post "/api/v1/admin/pay_periods/#{period.id}/add_usual_pay", params: { employee_ids: [ new_hire.id ] }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(period.payroll_items.reload.find_by!(employee: new_hire).gross_pay).to eq(2000.to_d)
    post "/api/v1/admin/pay_periods/#{period.id}/approve", as: :json
    expect(response).to have_http_status(:ok), response.body
  end

  it "never expects a $0 salary, so approval works as on main" do
    post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: { employee_ids: [ hourly.id, salaried.id, new_hire.id ] }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(entries.fetch("missing_regulars")).to eq([])
    expect(entries.fetch("outstanding")).to eq([])
    post "/api/v1/admin/pay_periods/#{period.id}/approve", as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(period.reload.payroll_items.where(employee: zero)).to be_empty
  end

  it "doesn't offer usual pay while this period's time records still need bringing in, and says so" do
    source = create(:time_tracking_source, company: company, source_type: "aire_services")
    create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: period)
    expect(PayrollSourceCoverage.acknowledgement_required?(period)).to be(true)
    post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: { employee_ids: [ hourly.id, salaried.id ],
      source_coverage_acknowledged: true, source_coverage_reason: "Hours entered by hand this period" }, as: :json
    expect(response).to have_http_status(:ok), response.body
    row = entries.fetch("missing_regulars").find { |entry| entry["employee_id"] == new_hire.id }
    expect(row).to include("usual_pay" => false, "resolved" => false, "pay_note" => PayrollExpectedEntries::TIME_RECORDS_NOTE)
    post "/api/v1/admin/pay_periods/#{period.id}/add_usual_pay", params: { employee_ids: [ new_hire.id ] }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("usual_pay_unavailable")
    expect(period.payroll_items.where(employee: new_hire)).to be_empty
  end
end
