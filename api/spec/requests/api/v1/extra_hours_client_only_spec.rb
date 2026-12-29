# frozen_string_literal: true

require "rails_helper"
require "csv"

# Extra hours for a person who is in neither file (universal workbook path).
# The client's hours land on the paycheck already saved on this payroll, so
# where it came from decides (PayrollSubmissions::SavedPaycheck): none or an
# empty one works; one an earlier import wrote is rebuilt from this import; a
# paycheck staff saved is refused and nothing on it changes. Made-up people
# and companies only.
RSpec.describe "Extra hours for someone in neither file", type: :request do
  include ActiveSupport::Testing::TimeHelpers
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

  # Each person's workbook row: [regular hours each week, tips, loan, one-time item].
  def workbook(rows = { ann => [ "40.00", "40.00" ] })
    csv_body = CSV.generate do |csv|
      csv << PayrollIntake::UniversalWorkbook::Template::COLUMNS
      rows.each do |person, (week1, week2, tips, loan, item)|
        csv << [ person.id, person.full_name, week1, week2, "", "", "", "", tips, tips ? "NO" : "", "",
          item ? "REIMBURSEMENT" : "", item ? "Uniform" : "", item, loan, "" ]
      end
    end
    portal_hours_upload(csv_body, period: pay_period, name: "hours.xlsx")
  end

  def send_rows(rows, file: workbook, based_on: nil)
    post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
      params: { payroll_workbook: file, no_changes: rows.empty?.to_s, changes: with_shown_rates(rows, end_date: pay_period.end_date).to_json, based_on_revision: based_on }.compact
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("data", "submissions", 0, "id")
  end

  def preview(submission_id, replaces: nil)
    params = { submission_id: submission_id }
    params.merge!(supersedes_package_id: replaces.dig("source_package", "package_id"), supersession_reason: "Client sent an update") if replaces
    post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: params, as: :json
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

  def staff_paycheck(employee, **attributes)
    create(:payroll_item, pay_period: pay_period, employee: employee, company: company, import_source: nil,
      employment_type: "hourly", hours_worked: 0, overtime_hours: 0, **attributes).tap(&:calculate!)
  end

  # Everything the review promises not to touch on a refused paycheck.
  def snapshot(item)
    item.reload
    [ item.attributes.except("updated_at", "created_at"), item.payroll_item_field_entries.map(&:attributes),
      item.payroll_item_deductions.map(&:attributes) ]
  end

  let(:refusal) { "Ken Sample already has a paycheck saved on this payroll. Add these hours there by hand, or decline with a reason." }
  let(:ken_hours) { [ { kind: "extra_hours", employee_id: ken.id, rate_source: "regular", hours: "2.00", workweek: 2 } ] }

  def expect_refused(item, rows: ken_hours, regular: "2.00", employee: ken)
    before = snapshot(item)
    body = preview(send_rows(rows))
    expect(body.dig("client_change_prefill", "rows").sole["error"]).to eq(refusal.sub("Ken Sample", employee.full_name))
    apply(body, employee: employee, regular: regular)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.to_json).to include("already has a paycheck saved on this payroll")
    expect(snapshot(item)).to eq(before)
  end

  it "puts the hours on when there is no saved paycheck" do
    apply(preview(send_rows(ken_hours)), employee: ken, regular: "2.00")
    expect(response).to have_http_status(:ok), response.body
    item = pay_period.payroll_items.find_by!(employee: ken)
    expect([ item.hours_worked, item.pay_rate, item.gross_pay ]).to eq([ BigDecimal("2"), BigDecimal("18"), BigDecimal("36") ])
  end

  it "refuses a paycheck staff saved at Ken's own rate, with tips, and changes nothing" do
    expect_refused(staff_paycheck(ken, pay_rate: 18.00, hours_worked: 10, reported_tips: 100))
  end

  it "refuses PTO at a hand-set $22.00 with no worked hours" do
    expect_refused(staff_paycheck(ken, pay_rate: 22.00, pto_hours: 8))
  end

  it "refuses no hours at a hand-set $22.00" do
    expect_refused(staff_paycheck(ken, pay_rate: 22.00))
  end

  it "refuses a saved-job row on top of 10 hours staff entered at $22.00 with no job line" do
    mara = create(:employee, company: company, first_name: "Mara", last_name: "Example", pay_rate: 16.00)
    kitchen = create(:employee_wage_rate, employee: mara, label: "Kitchen", rate: 16.00, is_primary: true)
    expect_refused(staff_paycheck(mara.reload, pay_rate: 22.00, hours_worked: 10), employee: mara,
      rows: [ { kind: "extra_hours", employee_id: mara.id, employee_wage_rate_id: kitchen.id, hours: "2.00", workweek: 2 } ])
  end

  it "rebuilds Ken's paycheck from this import when an earlier import wrote it, and withdrawal brings nothing back" do
    # Revision 1: Ken's workbook row has 10 hours, $100 tips, a $25 loan and a $40 item.
    first = preview(send_rows([], file: workbook(ann => [ "40.00", "40.00" ], ken => [ "10.00", "0.00", "100.00", "25.00", "40.00" ])))
    apply(first, employee: ken)
    expect(response).to have_http_status(:ok), response.body
    item = pay_period.payroll_items.find_by!(employee: ken)
    expect([ item.hours_worked, item.reported_tips, item.loan_deduction ]).to eq([ BigDecimal("10"), BigDecimal("100"), BigDecimal("25") ])
    expect(item.payroll_item_field_entries.where(source: "import").sum(:amount)).to eq(BigDecimal("40"))

    # Revision 2: no file row for Ken, and 2 client hours.
    second = preview(send_rows(ken_hours, based_on: 1), replaces: first)
    expect(second.dig("client_change_prefill", "rows").sole).not_to have_key("error")
    apply(second, employee: ken, regular: "2.00")
    expect(response).to have_http_status(:ok), response.body
    item.reload
    expect([ item.hours_worked, item.overtime_hours, item.pto_hours, item.reported_tips, item.tips_paid_out, item.loan_deduction, item.bonus ])
      .to eq([ BigDecimal("2"), 0, 0, 0, 0, 0, 0 ])
    expect(item.payroll_item_field_entries.where(source: "import")).to be_empty
    expect(item.gross_pay).to eq(BigDecimal("36"))

    # Revision 3 withdraws the client's hours: none of revision 1's amounts come back.
    apply(preview(send_rows([], based_on: 2), replaces: second), employee: ken)
    expect(response).to have_http_status(:ok), response.body
    item.reload
    expect([ item.hours_worked, item.reported_tips, item.loan_deduction ]).to eq([ 0, 0, 0 ])
    expect(item.payroll_item_field_entries.where(source: "import")).to be_empty
  end

  it "refuses once staff changed a paycheck an earlier import wrote" do
    first = preview(send_rows([], file: workbook(ann => [ "40.00", "40.00" ], ken => [ "10.00", "0.00", "100.00" ])))
    apply(first, employee: ken)
    expect(response).to have_http_status(:ok), response.body
    item = pay_period.payroll_items.find_by!(employee: ken)
    travel_to(1.minute.from_now) { item.update!(reported_tips: 120) }

    before = snapshot(item)
    second = preview(send_rows(ken_hours, based_on: 1), replaces: first)
    expect(second.dig("client_change_prefill", "rows").sole["error"]).to eq(refusal)
    apply(second, employee: ken, regular: "2.00")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(snapshot(item)).to eq(before)
  end
end
