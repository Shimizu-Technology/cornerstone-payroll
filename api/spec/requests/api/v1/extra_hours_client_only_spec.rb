# frozen_string_literal: true

require "rails_helper"
require "csv"

# Extra hours for a person who is in neither file: the client's change is all
# the import has for them, so it goes on top of their saved paycheck. Staff's
# own rate, job lines, tips, loan and bonus on that paycheck stay. Made-up
# people and companies only.
RSpec.describe "Extra hours for someone in neither file", type: :request do
  let(:organization) { create(:organization) }
  let(:stored_objects) { {} }
  let(:storage) do
    entries = stored_objects
    Object.new.tap do |store|
      store.define_singleton_method(:upload) { |key, data, **| entries[key] = data.respond_to?(:read) ? File.binread(data.path) : data }
      store.define_singleton_method(:download_with_limit) { |key, max_bytes:| entries.fetch(key).byteslice(0, max_bytes) }
      store.define_singleton_method(:delete) { |key| entries.delete(key) }
    end
  end
  let(:company) do
    create(:company, organization: organization, name: "Synthetic Grill Co", pay_frequency: "biweekly",
      payroll_intake_source_types: [ "cornerstone_workbook" ])
  end
  let(:staff) { create(:user, organization: organization, company: company, role: "admin") }
  let(:client_user) do
    user = create(:user, organization: organization, company: company, role: "client")
    CompanyAssignment.create!(user: user, company: company)
    user
  end
  let!(:workweek) do
    CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: staff, confirmed_at: Time.current, notes: "Confirmed Sunday workweek")
  end
  let!(:pay_period) do
    create(:pay_period, company: company, company_workweek: workweek, start_date: Date.new(2026, 6, 14),
      end_date: Date.new(2026, 6, 27), pay_date: Date.new(2026, 7, 3), status: "draft")
  end
  # Ken has no saved job: payroll pays him at his own $18.00/hr.
  let!(:ken) { create(:employee, company: company, first_name: "Ken", last_name: "Sample", pay_rate: 18.00) }
  # Ann is the only person in the workbook.
  let!(:ann) { create(:employee, company: company, first_name: "Ann", last_name: "Sample", pay_rate: 15.00) }
  let(:ref) { "#{pay_period.start_date.iso8601}_#{pay_period.end_date.iso8601}" }

  before do
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(ClientDocumentScanner).to receive(:adapter).and_return(ClientDocumentScanner::Noop.new)
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: 2026)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    allow(PayrollSubmissions::Catalog).to receive(:today).and_return(Date.new(2026, 6, 28))
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 6, 28))
    stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, client_user, company)
    stub_portal_user(Api::V1::Admin::PayrollImportsController, staff, company)
  end

  def workbook
    csv_body = CSV.generate do |csv|
      csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
      csv << [ ann.id, ann.full_name, "40.00", "40.00", "", "", "", "", "", "", "", "", "", "", "", "" ]
    end
    portal_hours_upload(csv_body, period: pay_period, name: "hours.xlsx")
  end

  def send_rows(rows)
    post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
      params: { payroll_workbook: workbook, no_changes: "false", changes: rows.to_json }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("data", "submissions", 0, "id")
  end

  def preview(submission_id)
    post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { submission_id: submission_id }, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  # Staff confirm replacing the saved paycheck, as in the review.
  def apply(body, employee:, regular: "6.50")
    rows = Array(body.dig("client_change_prefill", "rows"))
    reviewed = rows.map do |row|
      { change_index: row["change_index"], hours: row["hours"], regular_hours: regular, overtime_hours: "0",
        workweek: row["workweek"], preview_token: row["preview_token"], decision: "apply" }.compact
    end
    post "/api/v1/admin/pay_periods/#{pay_period.id}/apply_import",
      params: { import_id: body.fetch("import_id"), portal_source_id: body.dig("portal_source", "selection_id"), confirm_client_changes: true,
        reviewed_changes: reviewed, force_overwrite: true, overwrite_employee_ids: [ employee.id ] },
      as: :json
  end

  def saved_paycheck(employee, **attributes)
    create(:payroll_item, pay_period: pay_period, employee: employee, company: company, import_source: nil,
      employment_type: "hourly", hours_worked: 10, overtime_hours: 0, **attributes)
  end

  it "stops, in preview and on apply, when Ken's saved paycheck pays his hours at a rate staff set by hand; nothing changes" do
    item = saved_paycheck(ken, pay_rate: 22.00, reported_tips: 100)
    item.calculate!
    before = item.reload.attributes.slice("hours_worked", "pay_rate", "reported_tips", "gross_pay")
    submission_id = send_rows([ { kind: "extra_hours", employee_id: ken.id, rate_source: "regular", hours: "6.50", workweek: 2 } ])

    body = preview(submission_id)
    message = "Ken Sample's saved paycheck pays 10.00 hours at $22.00, not the regular pay rate of $18.00."
    expect(body.dig("client_change_prefill", "rows").sole["error"]).to include(message)
    apply(body, employee: ken)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.to_json).to include("saved paycheck pays 10.00 hours at $22.00")
    expect(item.reload.attributes.slice("hours_worked", "pay_rate", "reported_tips", "gross_pay")).to eq(before)
  end

  it "stops when Ken's saved paycheck has job lines" do
    item = saved_paycheck(ken, pay_rate: 18.00, wage_rate_hours: [ { label: "Catering", rate: 20.0, regular_hours: 10, overtime_hours: 0 } ])
    submission_id = send_rows([ { kind: "extra_hours", employee_id: ken.id, rate_source: "regular", hours: "6.50", workweek: 2 } ])
    expect(preview(submission_id).dig("client_change_prefill", "rows").sole["error"]).to include("saved paycheck has hours on job lines")
    expect(item.reload.hours_worked).to eq(BigDecimal("10"))
  end

  it "adds Ken's hours at $18.00 and keeps his saved tips, tips paid out, loan and bonus" do
    item = saved_paycheck(ken, pay_rate: 18.00, reported_tips: 100, tips_paid_out: 40, loan_deduction: 25, bonus: 50, bonus_source: "manual")
    submission_id = send_rows([ { kind: "extra_hours", employee_id: ken.id, rate_source: "regular", hours: "6.50", workweek: 2 } ])
    body = preview(submission_id)
    expect(body.dig("client_change_prefill", "rows").sole).not_to have_key("error")
    apply(body, employee: ken)
    expect(response).to have_http_status(:ok), response.body

    item.reload
    expect([ item.hours_worked, item.overtime_hours, item.pay_rate ]).to eq([ BigDecimal("16.50"), BigDecimal("0"), BigDecimal("18.00") ])
    expect([ item.reported_tips, item.tips_paid_out, item.loan_deduction, item.bonus ]).to eq([ BigDecimal("100"), BigDecimal("40"), BigDecimal("25"), BigDecimal("50") ])
    # Ann came from the workbook: her row is built from it as before.
    expect(pay_period.payroll_items.find_by!(employee: ann).hours_worked).to eq(BigDecimal("80"))
  end

  # Main had this too: a saved-job extra-hours row for someone in neither
  # file zeroed the saved tips and tips paid out and replaced the loan.
  it "keeps the saved tips, tips paid out and loan when the hours are for a saved job" do
    mara = create(:employee, company: company, first_name: "Mara", last_name: "Example", pay_rate: 16.00)
    kitchen = create(:employee_wage_rate, employee: mara, label: "Kitchen", rate: 16.00, is_primary: true)
    item = saved_paycheck(mara, pay_rate: 16.00, reported_tips: 100, tips_paid_out: 40, loan_deduction: 25,
      wage_rate_hours: [ { employee_wage_rate_id: kitchen.id, label: "Kitchen", rate: 16.0, regular_hours: 10, overtime_hours: 0, is_primary: true, active: true } ])
    submission_id = send_rows([ { kind: "extra_hours", employee_id: mara.id, employee_wage_rate_id: kitchen.id, hours: "2.00", workweek: 2 } ])
    apply(preview(submission_id), employee: mara, regular: "2.00")
    expect(response).to have_http_status(:ok), response.body

    item.reload
    expect(item.hours_worked).to eq(BigDecimal("12"))
    expect([ item.reported_tips, item.tips_paid_out, item.loan_deduction ]).to eq([ BigDecimal("100"), BigDecimal("40"), BigDecimal("25") ])
  end
end
