# frozen_string_literal: true

require "rails_helper"
require "csv"
require "pdf/reader"
require "roo"

# The imported payroll register and the combined reports read an imported
# paycheck's regular hours from ImportedPaycheckHours, so they always agree.
RSpec.describe ImportedPaycheckHours, type: :request do
  let(:company) { create(:company) }

  def imported_paycheck(key, hours_total:, hours_breakdown:)
    batch = create(:historical_import_batch, company: company, status: "locked", locked_at: Time.current)
    period = HistoricalPayPeriod.create!(company: company, historical_import_batch: batch, external_key: "period-#{key}",
      source_label: "Payroll #{key}", period_type: "regular", start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14),
      pay_date: Date.new(2026, 4, 20), paycheck_count: 1, totals: {})
    employee = create(:employee, company: company)
    worker = HistoricalWorker.create!(company: company, historical_import_batch: batch, employee: employee,
      external_key: "worker-#{key}", source_name: employee.full_name, normalized_name: employee.full_name.downcase,
      source_status: "active", mapping_status: "exact_match")
    HistoricalPaycheck.create!(company: company, historical_import_batch: batch, historical_pay_period: period,
      historical_worker: worker, employee: employee, external_key: "check-#{key}", source_employee_name: employee.full_name,
      source_row_number: 1, source_status: "paid", reconciliation_status: "matched", period_start: period.start_date,
      period_end: period.end_date, pay_date: period.pay_date, gross_pay: 1_000, adjusted_gross: 1_000, net_pay: 850,
      hours_total: hours_total, hours_breakdown: hours_breakdown)
  end

  def views(paycheck)
    register = ImportedPayrollRegister.new(company_id: company.id, historical_pay_period_id: paycheck.historical_pay_period_id).call
    reporting = UnifiedPayrollReporting.new(company_id: company.id,
      period: PayrollReportingPeriod.new(start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 30)))
    paychecks = reporting.historical_paychecks.select { |check| check.id == paycheck.id }
    combined = reporting.add_historical_to_employee_row({}, paychecks)
    {
      register_row: register.fetch(:employees).sole.fetch(:hours_worked).to_d,
      register_summary: register.fetch(:summary).fetch(:worked_hours).to_d,
      pay_history_row: reporting.history_row(paychecks.sole).fetch(:hours_worked).to_d,
      combined_report: combined.fetch(:worked_hours).to_d,
      combined_hours: [ register.dig(:summary, :combined_hours).to_d, combined.fetch(:combined_hours).to_d ]
    }
  end

  it "derives regular hours from the imported total when the source records no regular line, in every view" do
    paycheck = imported_paycheck("no-regular", hours_total: 45, hours_breakdown: [ { "label" => "Overtime", "amount" => "5" } ])

    figures = views(paycheck)

    expect(figures.except(:combined_hours).values).to all(eq(40))
    expect(figures.fetch(:combined_hours)).to eq([ 45, 45 ])
  end

  it "keeps the source's labeled regular hours in every view" do
    # The 2 sick hours aren't a kind the reports split out; the labeled
    # regular line still wins over the derived 38.
    paycheck = imported_paycheck("labeled", hours_total: 45, hours_breakdown: [
      { "label" => "Regular", "amount" => "36" }, { "label" => "Overtime", "amount" => "5" },
      { "label" => "Holiday", "amount" => "2" }, { "label" => "Sick", "amount" => "2" }
    ])

    figures = views(paycheck)

    expect(figures.except(:combined_hours).values).to all(eq(36))
    expect(figures.fetch(:combined_hours)).to eq([ 45, 45 ])
  end

  it "never derives negative regular hours" do
    paycheck = imported_paycheck("over", hours_total: 4, hours_breakdown: [ { "label" => "Overtime", "amount" => "5" } ])

    expect(views(paycheck).except(:combined_hours).values).to all(eq(0))
  end

  it "subtracts a line matching multiple non-regular patterns only once when no regular line exists" do
    paycheck = imported_paycheck("combined-label", hours_total: 40, hours_breakdown: [
      { "label" => "Holiday Overtime", "amount" => "4" }
    ])

    figures = views(paycheck)

    expect(figures.except(:combined_hours).values).to all(eq(36))
    expect(figures.fetch(:combined_hours)).to eq([ 40, 40 ])
  end

  it "keeps imported register combined hours identical across JSON, preview payload, PDF, CSV and XLSX" do
    admin = create(:user, company: company, role: "admin")
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(admin)
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user_id).and_return(admin.id)
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_company_id).and_return(company.id)

    paycheck = imported_paycheck("export-parity", hours_total: 45, hours_breakdown: [
      { "label" => "Regular", "amount" => "36" },
      { "label" => "Overtime", "amount" => "5" },
      { "label" => "Holiday", "amount" => "2" },
      { "label" => "Sick", "amount" => "2" }
    ])
    pay_run_key = "imported:#{paycheck.historical_pay_period_id}"

    # JSON (also powers the web register preview)
    get "/api/v1/admin/reports/payroll_register", params: { pay_run_key: pay_run_key }
    expect(response).to have_http_status(:ok)
    json = response.parsed_body.fetch("report")
    expect(json.dig("summary", "combined_hours").to_d).to eq(45)
    expect(json.dig("summary", "total_hours").to_d).to eq(45)
    expect(json.dig("summary", "worked_hours").to_d).to eq(36)
    expect(json.fetch("employees").sole.fetch("combined_hours").to_d).to eq(45)

    # PDF
    get "/api/v1/admin/reports/payroll_register_pdf", params: { pay_run_key: pay_run_key }
    expect(response).to have_http_status(:ok)
    pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(pdf_text).to match(/Combined Hours \(Regular \+ OT \+ Holiday \+ PTO\)\s+45\.00/)

    # CSV
    get "/api/v1/admin/reports/payroll_register_csv", params: { pay_run_key: pay_run_key }
    expect(response).to have_http_status(:ok)
    csv_rows = CSV.parse(response.body, headers: true)
    expect(csv_rows.first["Combined Hours"].to_d).to eq(45)
    expect(csv_rows[-1]["Combined Hours"].to_d).to eq(45)

    # XLSX
    get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_run_key: pay_run_key }
    expect(response).to have_http_status(:ok)
    file = Tempfile.new([ "imported_register_parity", ".xlsx" ])
    file.binmode
    file.write(response.body)
    file.close
    sheet = Roo::Excelx.new(file.path).sheet("Employees")
    headers = sheet.row(4)
    combined_idx = headers.index("Combined Hours")
    expect(sheet.row(5)[combined_idx].to_d).to eq(45)
    expect(sheet.row(6)[combined_idx].to_d).to eq(45)
  ensure
    file&.unlink
  end

  it "keeps imported register combined hours aligned at each scope for mixed employee and contractor runs" do
    admin = create(:user, company: company, role: "admin")
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(admin)
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user_id).and_return(admin.id)
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_company_id).and_return(company.id)

    batch = create(:historical_import_batch, company: company, status: "locked", locked_at: Time.current)
    period = HistoricalPayPeriod.create!(company: company, historical_import_batch: batch, external_key: "period-mixed-hours",
      source_label: "Payroll Mixed", period_type: "regular", start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14),
      pay_date: Date.new(2026, 4, 20), paycheck_count: 2, totals: {})

    w2_employee = create(:employee, company: company, first_name: "Alex", last_name: "Employee", employment_type: "hourly")
    contractor = create(:employee, company: company, first_name: "Casey", last_name: "Contractor", employment_type: "contractor")

    [
      [ w2_employee, "w2", 1, 45, [
        { "label" => "Regular", "amount" => "36" }, { "label" => "Overtime", "amount" => "5" },
        { "label" => "Holiday", "amount" => "2" }, { "label" => "Sick", "amount" => "2" }
      ] ],
      [ contractor, "1099", 2, 12, [
        { "label" => "Regular", "amount" => "10" }, { "label" => "Sick", "amount" => "2" }
      ] ]
    ].each do |person, tag, row_num, hours_total, breakdown|
      hw = HistoricalWorker.create!(company: company, historical_import_batch: batch, employee: person,
        external_key: "worker-mixed-#{tag}", source_name: person.full_name, normalized_name: person.full_name.downcase,
        source_status: "active", mapping_status: "exact_match")
      HistoricalPaycheck.create!(company: company, historical_import_batch: batch, historical_pay_period: period,
        historical_worker: hw, employee: person, external_key: "check-mixed-#{tag}", source_employee_name: person.full_name,
        source_row_number: row_num, source_status: "paid", reconciliation_status: "matched", period_start: period.start_date,
        period_end: period.end_date, pay_date: period.pay_date, gross_pay: 1_000, adjusted_gross: 1_000, net_pay: 850,
        hours_total: hours_total, hours_breakdown: breakdown)
    end

    pay_run_key = "imported:#{period.id}"

    # JSON / preview: employee summary reports W-2 combined hours (45); contractor row carries its own 12.
    get "/api/v1/admin/reports/payroll_register", params: { pay_run_key: pay_run_key }
    expect(response).to have_http_status(:ok)
    json = response.parsed_body.fetch("report")
    expect(json.dig("summary", "combined_hours").to_d).to eq(45)
    expect(json.dig("summary", "total_hours").to_d).to eq(45)
    expect(json.fetch("employees").sole.fetch("combined_hours").to_d).to eq(45)
    expect(json.fetch("contractors").sole.fetch("combined_hours").to_d).to eq(12)

    # PDF: employee summary shows 45.00.
    get "/api/v1/admin/reports/payroll_register_pdf", params: { pay_run_key: pay_run_key }
    expect(response).to have_http_status(:ok)
    pdf_text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(pdf_text).to match(/Combined Hours \(Regular \+ OT \+ Holiday \+ PTO\)\s+45\.00/)

    # CSV: worker rows carry 45 and 12; combined worker footer totals 57.
    get "/api/v1/admin/reports/payroll_register_csv", params: { pay_run_key: pay_run_key }
    expect(response).to have_http_status(:ok)
    csv_rows = CSV.parse(response.body, headers: true)
    expect(csv_rows.find { |row| row["Employee Name"] == w2_employee.full_name }["Combined Hours"].to_d).to eq(45)
    expect(csv_rows.find { |row| row["Employee Name"] == contractor.full_name }["Combined Hours"].to_d).to eq(12)
    expect(csv_rows[-1]["Combined Hours"].to_d).to eq(57)

    # XLSX: Employees sheet totals 45; Contractors sheet totals 12.
    get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_run_key: pay_run_key }
    expect(response).to have_http_status(:ok)
    file = Tempfile.new([ "imported_register_mixed_parity", ".xlsx" ])
    file.binmode
    file.write(response.body)
    file.close
    workbook = Roo::Excelx.new(file.path)

    emp_sheet = workbook.sheet("Employees")
    emp_combined_idx = emp_sheet.row(4).index("Combined Hours")
    expect(emp_sheet.row(5)[emp_combined_idx].to_d).to eq(45)
    expect(emp_sheet.row(6)[emp_combined_idx].to_d).to eq(45)

    con_sheet = workbook.sheet("Contractors")
    con_combined_idx = con_sheet.row(4).index("Combined Hours")
    expect(con_sheet.row(5)[con_combined_idx].to_d).to eq(12)
    expect(con_sheet.row(6)[con_combined_idx].to_d).to eq(12)
  ensure
    file&.unlink
  end
end
