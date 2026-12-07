# frozen_string_literal: true

require "rails_helper"

RSpec.describe "B-06 worksheet drafts on a payroll intake apply", type: :request do
  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization, payroll_intake_source_types: [ "spike_email" ]) }
  let!(:admin_user) { create(:user, company: company, organization: organization, role: "admin") }
  let!(:company_workweek) do
    CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", effective_on: Date.new(2026, 1, 1),
      confirmed_by: admin_user, confirmed_at: Time.current, notes: "Confirmed for intake draft tests")
  end
  let!(:tax_table) do
    TaxTable.find_by(tax_year: 2026, filing_status: "single", pay_frequency: "biweekly") ||
      create(:tax_table, tax_year: 2026, filing_status: "single", pay_frequency: "biweekly")
  end
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 6, 14), end_date: Date.new(2026, 6, 27),
      pay_date: Date.new(2026, 7, 3), status: "draft")
  end
  let!(:alice) { create(:employee, company: company, first_name: "Alice", last_name: "Barista", pay_rate: 15.00) }
  let!(:bob) { create(:employee, company: company, first_name: "Bob", last_name: "Roaster", pay_rate: 16.00) }
  let!(:cara) { create(:employee, company: company, first_name: "Cara", last_name: "Sample", pay_rate: 16.00) }

  before do
    allow_any_instance_of(Api::V1::Admin::PayrollIntakeImportsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayrollIntakeImportsController).to receive(:current_user).and_return(admin_user)
    %w[payroll_intake_rows payroll_intake_documents].each do |table|
      ApplicationRecord.connection.execute("ALTER TABLE #{table} DISABLE TRIGGER fill_#{table}_company_id")
    end
  end

  def spike_text
    <<~TEXT
      Spike Coffee Roasters Payroll
      Pay period: 06/14/2026 - 06/27/2026
      Employee,Week 1 Hours,Week 2 Hours,Week 1 Tips,Week 2 Tips
      Alice Barista,38,42,$50.25,$75.75
      Bob Roaster,20,21,$10.00,$15.00
    TEXT
  end

  def preview!
    post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/preview", params: { source_type: "spike_email", pasted_text: spike_text }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("import")
  end

  def apply!(import, extra = {})
    post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/#{import.fetch('id')}/apply", params: {
      acknowledge_warnings: true,
      rows: import.fetch("rows").map { |row| { id: row.fetch("id"), disposition: "included", employee_id: row.fetch("employee_id") } }
    }.merge(extra), as: :json
  end

  def draft!
    PayPeriodWorksheetDraft.create!(pay_period: pay_period, company: company, lock_version: 3, payload: {
      "employees" => { alice.id.to_s => { "tips" => { "amount" => 9, "pool" => "" }, "payroll_field_inputs" => { "7" => { "mode" => "default" } } },
                       cara.id.to_s => { "bonus" => 25 } },
      "additional_employee_ids" => []
    })
  end

  def draft = PayPeriodWorksheetDraft.find_by(pay_period_id: pay_period.id)

  it "prompts before replacing draft edits, then keeps unrelated ones when payroll.firm_ops is on" do
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin_user)
    draft!
    import = preview!

    apply!(import)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "worksheet_draft_overlap", "current_lock_version" => 3, "current_worksheet_revision" => 0)
    expect(response.parsed_body["overlapping"]).to eq([ { "employee_id" => alice.id, "fields" => [ "tips" ], "employee_name" => alice.full_name } ])
    expect(pay_period.payroll_items).to be_empty

    apply!(import, confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 2, expected_worksheet_revision: 0)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("worksheet_draft_conflict")

    apply!(import, confirm_worksheet_draft_overlap: true, expected_draft_lock_version: 3, expected_worksheet_revision: 0)
    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.payroll_items.find_by!(employee_id: alice.id).reported_tips.to_f).to eq(126.0)
    expect(draft.payload["employees"]).to eq(
      alice.id.to_s => { "payroll_field_inputs" => { "7" => { "mode" => "default" } } }, cara.id.to_s => { "bonus" => 25 }
    )
    expect(draft.lock_version).to eq(4)
    expect(pay_period.reload.worksheet_revision).to eq(1)
  end

  it "does not prompt about, or clear draft edits for, an employee the apply skips as not ready" do
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin_user)
    bob.update_columns(readiness_gate_enforced: true, payment_delivery_method: nil)
    PayPeriodWorksheetDraft.create!(pay_period: pay_period, company: company, lock_version: 1,
      payload: { "employees" => { bob.id.to_s => { "tips" => { "amount" => 4, "pool" => "" } } }, "additional_employee_ids" => [] })
    import = preview!

    apply!(import)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("results", "skipped").map { |row| row["employee_id"] }).to include(bob.id)
    expect(draft.payload["employees"]).to eq(bob.id.to_s => { "tips" => { "amount" => 4, "pool" => "" } })
    expect(pay_period.reload.worksheet_revision).to eq(1)
  end

  it "clears a stale draft and bumps the revision without prompting when payroll.firm_ops is off" do
    draft!
    import = preview!

    apply!(import, expected_draft_lock_version: 99, expected_worksheet_revision: 99)
    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.payroll_items.count).to eq(2)
    expect(draft).to be_nil
    expect(pay_period.reload.worksheet_revision).to eq(1)
  end
end
