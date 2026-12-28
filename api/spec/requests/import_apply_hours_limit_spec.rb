# frozen_string_literal: true

require "rails_helper"

# Import Apply follows the worksheet's hours rules (PayrollHoursLimit): hours
# no paycheck in the period could hold are refused with the person named, and
# high but possible hours typed over a row need staff to confirm exactly those
# hours. Rows from the file that no one changed are never asked about.
RSpec.describe "Import Apply hours limit", type: :request do
  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization, payroll_intake_source_types: [ "spike_email" ]) }
  let!(:admin_user) { create(:user, company: company, role: "admin") }
  let!(:company_workweek) do
    CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "confirmed", effective_on: Date.new(2026, 1, 1),
      confirmed_by: admin_user, confirmed_at: Time.current, notes: "Confirmed for Spike payroll intake")
  end
  let!(:tax_table) do
    TaxTable.find_by(tax_year: 2026, filing_status: "single", pay_frequency: "biweekly") ||
      create(:tax_table, tax_year: 2026, filing_status: "single", pay_frequency: "biweekly")
  end
  # Two weeks: the question starts above 168 hours, the refusal above 336.
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 6, 14), end_date: Date.new(2026, 6, 27),
      pay_date: Date.new(2026, 7, 3), status: "draft")
  end
  let!(:alice) { create(:employee, company: company, first_name: "Alice", last_name: "Barista", pay_rate: 15.00) }
  let!(:bob) { create(:employee, company: company, first_name: "Bob", last_name: "Roaster", pay_rate: 16.00) }

  before do
    allow_any_instance_of(Api::V1::Admin::PayrollIntakeImportsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayrollIntakeImportsController).to receive(:current_user).and_return(admin_user)
  end

  def preview(alice_weeks: [ 38, 42 ])
    text = <<~TEXT
      Spike Coffee Roasters Payroll
      Pay period: 06/14/2026 - 06/27/2026
      Employee,Week 1 Hours,Week 2 Hours,Week 1 Tips,Week 2 Tips
      Alice Barista,#{alice_weeks.join(',')},$50.25,$75.75
      Bob Roaster,20,21,$10.00,$15.00
    TEXT
    post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/preview", params: { source_type: "spike_email", pasted_text: text }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("import")
  end

  # The rows as the import window sends them: every value, typed or not.
  def apply(import, typed: {}, confirmations: nil)
    rows = import.fetch("rows").map do |row|
      sent = row.slice("id", "employee_id", "week1_hours", "week2_hours", "regular_hours", "overtime_hours").merge("include" => true)
      row.fetch("employee_id") == alice.id ? sent.merge(typed) : sent
    end
    post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/#{import.fetch('id')}/apply",
      params: { acknowledge_warnings: true, rows: rows, **(confirmations ? { high_hours_confirmations: confirmations } : {}) }, as: :json
  end

  def alice_row(import) = import.fetch("rows").find { |row| row.fetch("employee_id") == alice.id }

  it "applies high hours from the file that no one changed without asking" do
    import = preview(alice_weeks: [ 100, 100 ])
    apply(import)

    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.payroll_items.find_by!(employee_id: alice.id)).to have_attributes(hours_worked: 80, overtime_hours: 120)
  end

  it "asks about high hours typed over a row, names the person, and applies them once exactly those hours are confirmed" do
    import = preview
    typed = { "holiday_hours" => 100 }
    apply(import, typed: typed)

    expect(response).to have_http_status(:unprocessable_entity)
    error = response.parsed_body.dig("results", "errors").sole
    expect(error).to include("row_id" => alice_row(import).fetch("id"), "name" => "Alice Barista", "code" => "high_hours",
      "question" => "180 hours in 14 days is more than 12 hours a day.",
      "error" => "Alice Barista: 180 hours in 14 days is more than 12 hours a day. Confirm these hours to apply them.")
    expect(response.parsed_body.dig("details", "row_errors").sole.fetch("error")).to start_with("Alice Barista: ")
    expect(pay_period.payroll_items.reload).to be_empty

    row = alice_row(import)
    other_hours = { row.fetch("id").to_s => { regular: row.fetch("regular_hours"), overtime: row.fetch("overtime_hours"), holiday: 99 } }
    apply(import, typed: typed, confirmations: other_hours)
    expect(response.parsed_body.dig("results", "errors").sole.fetch("code")).to eq("high_hours")

    confirmed = { row.fetch("id").to_s => { regular: row.fetch("regular_hours"), overtime: row.fetch("overtime_hours"), holiday: 100 } }
    apply(import, typed: typed, confirmations: confirmed)
    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.payroll_items.find_by!(employee_id: alice.id)).to have_attributes(hours_worked: 78, overtime_hours: 2, holiday_hours: 100)
  end

  it "compares the confirmation with the hours that will be paid, not only the typed ones" do
    import = preview
    row = alice_row(import)
    # Only holiday hours typed: regular and overtime come from the file (78 and 2 for 38 + 42).
    rows = import.fetch("rows").map do |entry|
      entry.slice("id", "employee_id", "week1_hours", "week2_hours").merge("include" => true,
        **(entry.fetch("employee_id") == alice.id ? { "holiday_hours" => 100.004 } : {}))
    end
    post_rows = ->(confirmed) do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_intake_imports/#{import.fetch('id')}/apply",
        params: { acknowledge_warnings: true, rows: rows, high_hours_confirmations: { row.fetch("id").to_s => confirmed } }, as: :json
    end

    # Only what was typed (nothing for regular and overtime) is not what would be paid.
    post_rows.call({ regular: 0, overtime: 0, holiday: 100.004 })
    error = response.parsed_body.dig("results", "errors").sole
    expect(error).to include("code" => "high_hours", "hours" => { "regular" => "78.0", "overtime" => "2.0", "holiday" => "100.0" })
    expect(pay_period.payroll_items.reload).to be_empty

    post_rows.call({ regular: 78, overtime: 2, holiday: 100 })
    expect(response).to have_http_status(:ok), response.body
    expect(pay_period.payroll_items.find_by!(employee_id: alice.id)).to have_attributes(hours_worked: 78, overtime_hours: 2, holiday_hours: 100)
  end

  it "refuses hours typed over a row that no paycheck could hold, naming the person, and applies no one" do
    import = preview
    apply(import, typed: { "holiday_hours" => 300 }, confirmations: { alice_row(import).fetch("id").to_s => { regular: 78, overtime: 2, holiday: 300 } })

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig("results", "errors").sole).to include("code" => "too_many_hours",
      "error" => "Alice Barista: 380 hours is too many for one paycheck. Check the regular, overtime and holiday hours.")
    expect(pay_period.payroll_items.reload).to be_empty
  end

  # The reviewed import (MoSa Revel, the universal workbook and client changes)
  # writes its rows first and refuses afterwards, inside the same transaction.
  describe "a reviewed import" do
    let(:session) { create(:payroll_intake_session, company: company, pay_period: pay_period) }
    let(:service) { PayrollIntake::ApplyService.new(session: session, actor: admin_user) }

    it "refuses a written paycheck no period could hold, naming the person, but leaves hours a paycheck already had" do
      too_many = create(:payroll_item, pay_period: pay_period, company: company, employee: alice, hours_worked: 400, overtime_hours: 6)
      kept = create(:payroll_item, pay_period: pay_period, company: company, employee: bob, hours_worked: 400)
      results = { success: [ { employee_id: too_many.employee_id }, { employee_id: kept.employee_id } ], skipped: [], errors: [] }

      service.send(:refuse_impossible_hours!, results, { bob.id => PayrollHoursLimit.hours_of(kept) })

      expect(results[:errors]).to eq([ { employee_id: alice.id, name: "Alice Barista", code: "too_many_hours",
        error: "Alice Barista: 406 hours is too many for one paycheck. Check the regular, overtime and holiday hours." } ])
    end
  end
end
