# frozen_string_literal: true

require "rails_helper"

# Issue #1057: a bonus run calculated through the API withholds by its
# supplemental method, Calculate explains it per employee, and the run's
# method can be overridden with a reason before approval.
RSpec.describe "Pay period supplemental withholding", type: :request do
  let!(:company) { create(:company) }
  let!(:admin) { create(:user, company: company, role: :admin) }
  let!(:employee) do
    create(:employee, company: company, employment_type: "hourly", pay_rate: 15, filing_status: "single", pay_frequency: "biweekly")
  end
  let(:headers) { { "X-Company-Id" => company.id.to_s } }
  let(:regular) do
    create(:pay_period, company: company, start_date: Date.new(2026, 10, 18), end_date: Date.new(2026, 10, 31), pay_date: Date.new(2026, 11, 6))
  end
  let(:bonus_run) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 19),
      pay_date: Date.new(2026, 11, 20), run_purpose: "bonus", includes_base_salary: false, includes_recurring_items: false)
  end

  before do
    allow($stdout).to receive(:puts)
    load Rails.root.join("db/seeds/tax_configs.rb")
    post "/api/v1/admin/pay_periods/#{regular.id}/run_payroll", params: { hours: { employee.id.to_s => { regular: 80, overtime: 0 } } }, headers: headers
    expect(response).to have_http_status(:ok), response.body
    regular.update_columns(status: "committed", committed_at: Time.current)
  end

  def calculate_bonus(amount)
    post "/api/v1/admin/pay_periods/#{bonus_run.id}/run_payroll", params: { bonuses: { employee.id.to_s => amount } }, headers: headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("results", "errors")).to be_empty
    bonus_run.payroll_items.find_by!(employee: employee)
  end

  it "withholds 22% on a $250 bonus and explains the method on the run and the paycheck" do
    expect(regular.payroll_items.first.withholding_tax).to eq(60.15)
    expect(calculate_bonus(250).withholding_tax).to eq(55.00)

    get "/api/v1/admin/pay_periods/#{bonus_run.id}", headers: headers
    expect(response).to have_http_status(:ok)
    body = response.parsed_body.fetch("pay_period")
    expect(body.fetch("supplemental_withholding")).to include("run_purpose" => "bonus", "method_choice" => true,
      "editable" => true, "flat_rate" => "0.22")
    expect(body.dig("supplemental_withholding", "resolution")).to include("method" => "flat_rate", "source" => "platform")
    expect(body.dig("supplemental_withholding", "guam_confirmation", "confirmed")).to be(false)
    item = body.fetch("payroll_items").find { |row| row["employee_id"] == employee.id }
    expect(item.dig("supplemental_withholding", "lines"))
      .to eq([ "Flat 22% of $250.00 = $55.00. Eligible: income tax withheld from regular pay on 2026-11-06." ])

    get "/api/v1/admin/pay_periods/#{regular.id}", headers: headers
    expect(response.parsed_body.dig("pay_period", "supplemental_withholding")).to be_nil
  end

  it "overrides the run's method with a reason, returning it to draft, and recalculates by aggregate" do
    calculate_bonus(250)
    expect(bonus_run.reload.status).to eq("calculated")

    patch "/api/v1/admin/pay_periods/#{bonus_run.id}/supplemental_withholding_method",
      params: { supplemental_withholding_method: "aggregate" }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("reason")

    patch "/api/v1/admin/pay_periods/#{bonus_run.id}/supplemental_withholding_method",
      params: { supplemental_withholding_method: "aggregate", reason: "Closer to actual for part-time staff" }, headers: headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("pay_period", "status")).to eq("draft")
    expect(response.parsed_body.dig("pay_period", "supplemental_withholding", "resolution"))
      .to include("method" => "aggregate", "source" => "run", "reason" => "Closer to actual for part-time staff", "set_by" => admin.name)
    expect(AuditLog.where(action: SupplementalWithholdingOverrideService::AUDIT_ACTION, record_id: bonus_run.id).count).to eq(1)

    expect(calculate_bonus(250).withholding_tax).to eq(30.00)
  end

  it "serializes the tax year's supplemental rates as exact decimals" do
    config = AnnualTaxConfig.for_year(2026)
    get "/api/v1/admin/tax_configs/#{config.id}", headers: headers
    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body
    body = body.fetch("tax_config", body)
    expect(body).to include("supplemental_flat_rate" => "0.22", "supplemental_mandatory_rate" => "0.37",
      "supplemental_mandatory_threshold" => "1000000.0")
  end

  it "refuses the override to a user without payroll operations access" do
    client = create(:user, company: company, role: "client")
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(client)

    patch "/api/v1/admin/pay_periods/#{bonus_run.id}/supplemental_withholding_method",
      params: { supplemental_withholding_method: "aggregate", reason: "Try" }, headers: headers
    expect(response).to have_http_status(:forbidden)
    expect(bonus_run.reload.supplemental_withholding_method).to be_nil
  end
end
