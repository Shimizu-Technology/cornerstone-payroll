# frozen_string_literal: true

require "rails_helper"

# "This year's payroll cost": the home page figure (dashboard ytd_totals) and
# the first thing in Reports (the annual summary's current-year row) are one
# number, the AnnualPayrollSummary total_payroll_cost for the payroll
# business clock's year, imported history included.
RSpec.describe "Client year payroll cost", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2026, 6, 1, 12)) { example.run } }

  let!(:company) { create(:company, name: "Cost Co") }
  let!(:department) { create(:department, company: company) }
  let!(:client_user) { create(:user, company: company, role: "client", email: "cost-client@example.com") }
  let!(:employee) { create(:employee, company: company, department: department, first_name: "Ana", last_name: "Sample") }

  before do
    CompanyAssignment.create!(user: client_user, company: company)
    sign_in_as(client_user, company)
  end

  def sign_in_as(user, company_for_request)
    [ Api::V1::Client::ReportsController, Api::V1::Client::PayPeriodsController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_user).and_return(user)
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company_for_request.id)
    end
  end

  # "Total payroll cost" on the finished payday page.
  def payday_cost(run)
    get "/api/v1/client/pay_periods/#{run.id}"
    expect(response).to have_http_status(:ok)
    response.parsed_body.dig("pay_period", "totals", "total_payroll_cost") || response.parsed_body.dig("totals", "total_payroll_cost")
  end

  # "Total payroll cost" as the payroll receipt PDF records it.
  def receipt_cost(run)
    PayrollRunReceipts::Generator.new(pay_period: run, run_kind: "regular").send(:build_totals).fetch("total_payroll_cost")
  end

  def committed_run(pay_date:, **attributes)
    create(:pay_period, :committed, company: company, start_date: pay_date - 17, end_date: pay_date - 4, pay_date: pay_date, **attributes)
  end

  # Pay 1,000 + untaxed pay 40 + employer Social Security 62 and Medicare 14.50 + retirement match 25 = 1,141.50.
  def paycheck(run, worker: employee, **attributes)
    create(:payroll_item, { pay_period: run, employee: worker, company: company, gross_pay: 1000, net_pay: 800,
      non_taxable_pay: 40, employer_social_security_tax: 62, employer_medicare_tax: 14.5, employer_retirement_match: 25 }.merge(attributes))
  end

  def imported_paycheck(total_payroll_cost:, pay_date: Date.new(2026, 3, 20), suffix: "a")
    batch = HistoricalImportBatch.create!(company: company, source_label: "QuickBooks #{suffix}", bundle_digest: "cost-#{company.id}-#{suffix}",
      importer_version: "quickbooks-online-payroll-v5", status: "locked", locked_at: Time.zone.parse("2026-03-25 09:00"), locked_by: client_user)
    period = HistoricalPayPeriod.create!(historical_import_batch: batch, company: company, external_key: "period-#{suffix}",
      source_label: "Payroll #{suffix}", start_date: pay_date - 19, end_date: pay_date - 6, pay_date: pay_date, paycheck_count: 1,
      totals: { "gross_pay" => "400", "net_pay" => "290" })
    worker = HistoricalWorker.create!(historical_import_batch: batch, company: company, employee: employee, external_key: "worker-#{suffix}",
      source_name: employee.full_name, normalized_name: employee.full_name.downcase, source_status: "active", mapping_status: "exact_match")
    HistoricalPaycheck.create!(historical_import_batch: batch, historical_pay_period: period, historical_worker: worker, company: company,
      employee: employee, external_key: "check-#{suffix}", source_employee_name: employee.full_name, source_row_number: 1,
      source_status: "paid", reconciliation_status: "matched", period_start: period.start_date, period_end: period.end_date,
      pay_date: pay_date, gross_pay: 400, adjusted_gross: 400, employee_taxes: 80, net_pay: 290,
      employer_taxes: 30.6, total_payroll_cost: total_payroll_cost)
  end

  def home_cost
    get "/api/v1/client/reports/dashboard"
    expect(response).to have_http_status(:ok)
    response.parsed_body.dig("stats", "ytd_totals").fetch("total_payroll_cost")
  end

  def reports
    get "/api/v1/client/reports/annual_payroll_summary"
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end

  def reports_cost
    body = reports
    row = body.dig("report", "years").find { |year| year["year"] == body.fetch("current_year") }
    row ? row.fetch("total_payroll_cost") : 0
  end

  def expect_home_and_reports(amount)
    expect(home_cost).to eq(amount)
    expect(reports_cost).to eq(amount)
  end

  it "counts imported history with this year's finished payroll, and not net pay" do
    paycheck(committed_run(pay_date: Date.new(2026, 4, 18)))
    imported_paycheck(total_payroll_cost: 430.6)

    expect_home_and_reports(1572.1)
    get "/api/v1/client/reports/dashboard"
    expect(response.parsed_body.dig("stats", "ytd_totals", "net_pay")).to eq(1090.0)
  end

  it "names the first payday the firm ran here, so a part-year total says where it starts" do
    paycheck(committed_run(pay_date: Date.new(2026, 9, 18)))
    paycheck(committed_run(pay_date: Date.new(2026, 10, 2)))
    body = reports
    row = body.dig("report", "years").find { |year| year["year"] == body.fetch("current_year") }
    expect(row).to include("cornerstone_payroll_count" => 2, "first_cornerstone_pay_date" => "2026-09-18")
  end

  it "says the client's first payday of the year by its pay schedule, so the page can tell whether earlier paydays are missing" do
    create(:company_pay_schedule, company: company)
    paycheck(committed_run(pay_date: Date.new(2026, 1, 20)))
    body = reports
    row = body.dig("report", "years").find { |year| year["year"] == body.fetch("current_year") }
    # Twice a month, paid 5 days after the period ends: Dec 16-31 is paid Jan 5.
    expect(row).to include("first_cornerstone_pay_date" => "2026-01-20", "first_scheduled_pay_date" => "2026-01-05")
  end

  it "leaves the first scheduled payday out when there's no schedule, or its dates are set by hand" do
    paycheck(committed_run(pay_date: Date.new(2026, 1, 20)))
    row = reports.dig("report", "years").find { |year| year["year"] == 2026 }
    expect(row["first_scheduled_pay_date"]).to be_nil

    create(:company_pay_schedule, company: company, period_rule: "manual", pay_date_rule: "manual", pay_date_offset_days: nil)
    row = reports.dig("report", "years").find { |year| year["year"] == 2026 }
    expect(row["first_scheduled_pay_date"]).to be_nil
  end

  it "leaves out a voided run and counts its correction" do
    voided = create(:pay_period, :voided, company: company, start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 14), pay_date: Date.new(2026, 4, 18))
    paycheck(voided)
    correction = create(:pay_period, :committed, company: company, start_date: voided.start_date, end_date: voided.end_date,
      pay_date: voided.pay_date, correction_status: "correction", source_pay_period: voided)
    paycheck(correction, gross_pay: 1100)

    expect_home_and_reports(1241.5)
  end

  it "leaves out a run that isn't finished" do
    paycheck(committed_run(pay_date: Date.new(2026, 4, 18)))
    %w[draft calculated approved].each_with_index do |status, index|
      run = create(:pay_period, company: company, status: status, start_date: Date.new(2026, 5, 1) + (index * 14),
        end_date: Date.new(2026, 5, 14) + (index * 14), pay_date: Date.new(2026, 5, 18) + (index * 14))
      paycheck(run, gross_pay: 9000)
    end

    expect_home_and_reports(1141.5)
  end

  it "is the pay alone for a company with only contractors" do
    contractor = create(:employee, :contractor, company: company, department: department)
    paycheck(committed_run(pay_date: Date.new(2026, 4, 18)), worker: contractor, employment_type: "contractor", gross_pay: 800, net_pay: 800,
      non_taxable_pay: 0, employer_social_security_tax: 0, employer_medicare_tax: 0, employer_retirement_match: 0)

    expect_home_and_reports(800.0)
  end

  it "is zero for a company with no payroll this year" do
    expect(reports.dig("report", "years")).to eq([])
    expect_home_and_reports(0.0)
  end

  it "takes the year from the payroll business clock, not the server's UTC date" do
    paycheck(committed_run(pay_date: Date.new(2026, 4, 18)))
    # 3 PM UTC on Dec 31 is already Jan 1 in Guam.
    travel_to(Time.utc(2026, 12, 31, 15))
    expect(reports.fetch("current_year")).to eq(2027)
    expect_home_and_reports(0.0)

    travel_to(Time.utc(2026, 12, 31, 13))
    expect(reports.fetch("current_year")).to eq(2026)
    expect_home_and_reports(1141.5)
  end

  it "is the same number the annual summary service gives for the year" do
    paycheck(committed_run(pay_date: Date.new(2026, 4, 18)))
    imported_paycheck(total_payroll_cost: 430.6)
    period = PayrollReportingPeriod.new(start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 12, 31), year: 2026)
    service = AnnualPayrollSummary.new(company: company, pay_period_scope: PayPeriod.client_finished).period_row(period)

    expect(home_cost).to eq(service.fetch(:total_payroll_cost))
  end

  # The lead's meaning: every dollar that leaves the business for payroll,
  # each employer contribution once, as the payday page and receipt count it.
  it "counts every employer contribution once, the same as the payday page and the receipt" do
    run = committed_run(pay_date: Date.new(2026, 4, 18))
    item = paycheck(run, non_taxable_pay: 0)
    mileage = create(:payroll_field_definition, company: company, name: "Mileage", tax_treatment: "non_taxable_addition")
    create(:payroll_item_field_entry, payroll_item: item, payroll_field_definition: mileage, amount: 40)
    health = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "benefit", name: "Employer health", active: true)
    PayrollItemDeduction.create!(payroll_item: item, deduction_type: health, category: "employer_contribution", label: "Employer health", amount: 100)
    hsa = create(:payroll_field_definition, :employer_contribution, company: company, name: "Employer HSA")
    create(:payroll_item_field_entry, payroll_item: item, payroll_field_definition: hsa, amount: 30)

    # 1,000 pay + 40 mileage + 76.50 employer taxes + 25 match + 100 health + 30 HSA.
    expect_home_and_reports(1271.5)
    expect(payday_cost(run)).to eq("1271.50")
    expect(receipt_cost(run)).to eq("1271.50")
  end

  it "counts an unconfirmed match copy once and says one paycheck couldn't be confirmed" do
    run = committed_run(pay_date: Date.new(2026, 4, 18))
    item = paycheck(run, non_taxable_pay: 0)
    mileage = create(:payroll_field_definition, company: company, name: "Mileage", tax_treatment: "non_taxable_addition")
    create(:payroll_item_field_entry, payroll_item: item, payroll_field_definition: mileage, amount: 40)
    health = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "benefit", name: "Employer health", active: true)
    PayrollItemDeduction.create!(payroll_item: item, deduction_type: health, category: "employer_contribution", label: "Employer health", amount: 100)
    hsa = create(:payroll_field_definition, :employer_contribution, company: company, name: "Employer HSA")
    create(:payroll_item_field_entry, payroll_item: item, payroll_field_definition: hsa, amount: 30)
    match = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "retirement", name: "401(k) Employer Match", active: true)
    PayrollItemDeduction.create!(payroll_item: item, deduction_type: match, category: "employer_contribution", label: "401(k) Employer Match", amount: 25)

    expect_home_and_reports(1271.5)
    body = reports
    row = body.dig("report", "years").find { |year| year["year"] == 2026 }
    expect(row.fetch("unconfirmed_employer_paycheck_count")).to eq(1)
    expect(body.dig("report", "totals", "unconfirmed_employer_paycheck_count")).to eq(1)

    # The annual totals' CSV, spreadsheet and PDF each say so once, in the client's words.
    note = "1 older paycheck has employer amounts we couldn't confirm. Ask #{company.organization.name} before using these totals."
    get "/api/v1/client/reports/annual_payroll_summary_csv"
    expect(response).to have_http_status(:ok)
    expect(CSV.parse(response.body).flatten.count(note)).to eq(1)

    get "/api/v1/client/reports/annual_payroll_summary_xlsx"
    expect(response).to have_http_status(:ok)
    workbook = Roo::Excelx.new(StringIO.new(response.body))
    cells = workbook.sheets.flat_map { |sheet| workbook.sheet(sheet).to_a.flatten }
    expect(cells.count(note)).to eq(1)

    get "/api/v1/client/reports/annual_payroll_summary_pdf"
    expect(response).to have_http_status(:ok)
    text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ").squish
    expect(text.scan("employer amounts we couldn't confirm").length).to eq(1)
    expect(text).to include("before using these totals")
  end

  it "doesn't add the note to the annual totals files when every employer amount is confirmed" do
    paycheck(committed_run(pay_date: Date.new(2026, 4, 18)))
    get "/api/v1/client/reports/annual_payroll_summary_csv"
    expect(response.body).not_to include("couldn't confirm")
    get "/api/v1/client/reports/annual_payroll_summary_pdf"
    expect(PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join(" ")).not_to include("couldn't confirm")
    get "/api/v1/client/reports/annual_payroll_summary_xlsx"
    workbook = Roo::Excelx.new(StringIO.new(response.body))
    expect(workbook.sheets.flat_map { |sheet| workbook.sheet(sheet).to_a.flatten }.join(" ")).not_to include("couldn't confirm")
  end

  it "is the sum of the year's finished paydays" do
    first = committed_run(pay_date: Date.new(2026, 3, 6))
    original = paycheck(first)
    paycheck(first, worker: create(:employee, company: company, department: department), gross_pay: 1500, net_pay: 1200,
      non_taxable_pay: 0, employer_social_security_tax: 93, employer_medicare_tax: 21.75, employer_retirement_match: 0)
    contractor = create(:employee, :contractor, company: company, department: department)
    paycheck(first, worker: contractor, employment_type: "contractor", gross_pay: 650, net_pay: 650, non_taxable_pay: 0,
      employer_social_security_tax: 0, employer_medicare_tax: 0, employer_retirement_match: 0)
    paycheck(first, worker: create(:employee, company: company, department: department), payroll_reversed_at: Time.current, payroll_reversed_by_id: client_user.id,
      payroll_reversal_reason: "Entered twice")

    second = committed_run(pay_date: Date.new(2026, 3, 20))
    paycheck(second)
    create(:payroll_item, :voided, pay_period: second, company: company, employee: create(:employee, company: company, department: department),
      gross_pay: 700, net_pay: 560, employer_social_security_tax: 43.4, employer_medicare_tax: 10.15)

    corrections = %w[2026-04-03 2026-04-17].map do |pay_date|
      create(:pay_period, :committed, company: company, cycle: "supplemental", run_purpose: "correction", corrects_pay_period: first,
        start_date: first.start_date, end_date: first.end_date, pay_date: Date.parse(pay_date))
    end
    paycheck(corrections.first, correction_for_payroll_item: original, gross_pay: 120, net_pay: 96, total_deductions: 24,
      non_taxable_pay: 0, employer_social_security_tax: 7.44, employer_medicare_tax: 1.74, employer_retirement_match: 3)
    paycheck(corrections.second, correction_for_payroll_item: original, gross_pay: -200, net_pay: -160, total_deductions: -40,
      non_taxable_pay: 0, employer_social_security_tax: -12.4, employer_medicare_tax: -2.9, employer_retirement_match: -5)

    paydays = PayPeriod.client_finished.where(company: company, pay_date: Date.new(2026, 1, 1)..Date.new(2026, 12, 31))
    expect(paydays.count).to eq(4)
    sum = paydays.sum(0.to_d) { |run| BigDecimal(payday_cost(run)) }

    expect(sum).to be_positive
    expect_home_and_reports(sum.to_f)
  end

  describe "who can see it" do
    before { paycheck(committed_run(pay_date: Date.new(2026, 4, 18))) }

    it "shows it to a view-only client, who already sees this year's pay" do
      viewer = create(:user, company: company, role: "client", client_access_level: "viewer", email: "cost-viewer@example.com")
      CompanyAssignment.create!(user: viewer, company: company)
      sign_in_as(viewer, company)

      expect(home_cost).to eq(1141.5)
    end

    it "refuses an employee" do
      worker_user = create(:user, company: company, role: "employee", email: "cost-employee@example.com")
      sign_in_as(worker_user, company)

      %w[dashboard annual_payroll_summary].each do |action|
        get "/api/v1/client/reports/#{action}"
        expect(response).to have_http_status(:forbidden)
        expect(response.body).not_to include("1141.5")
      end
    end

    it "refuses another company" do
      other = create(:company)
      sign_in_as(client_user, other)

      %w[dashboard annual_payroll_summary].each do |action|
        get "/api/v1/client/reports/#{action}"
        expect(response.status).to be_in([ 403, 404 ])
        expect(response.body).not_to include("1141.5")
      end
    end
  end

  describe "the cached home figure" do
    before { allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new) }

    # A request commits in its own transaction, which is what moves a row's xmin.
    def committed_separately(&block)
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end

    it "reads again when any row the figure is built from changes" do
      run = committed_run(pay_date: Date.new(2026, 4, 18))
      item = paycheck(run)
      allowance = create(:payroll_field_definition, company: company, name: "Uniform allowance", tax_treatment: "non_taxable_addition")
      entry = create(:payroll_item_field_entry, payroll_item: item, payroll_field_definition: allowance, amount: 10)
      benefit = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "other", name: "Employer benefit", active: true)
      deduction = PayrollItemDeduction.create!(payroll_item: item, deduction_type: benefit, category: "employer_contribution", label: "Employer benefit", amount: 30)
      imported = imported_paycheck(total_payroll_cost: 430.6)
      adjustment = HistoricalPaycheckAdjustment.create!(company: company, historical_paycheck: imported, created_by: client_user, kind: "correction",
        effective_pay_date: imported.pay_date, filing_year: 2026, filing_quarter: 1, reason: "Correct imported wages after review",
        idempotency_key: "cost-adjustment-#{company.id}", gross_pay: 50, adjusted_gross: 50, net_pay: 40, total_payroll_cost: 55)

      changes = {
        "a paycheck's pay" => -> { item.update_columns(gross_pay: 1200) },
        "a paycheck's employer tax" => -> { item.update_columns(employer_social_security_tax: 70) },
        "a line on a paycheck" => -> { entry.update_columns(amount: 15) },
        "an employer contribution" => -> { deduction.update_columns(amount: 45) },
        "an imported paycheck" => -> { imported.update_columns(total_payroll_cost: 500) },
        "an imported correction" => -> { adjustment.update_columns(total_payroll_cost: 65) },
        "an imported batch" => -> { imported.historical_import_batch.update_columns(status: "applied") },
        "a payroll leaving the finished set" => -> { run.update_columns(status: "draft") }
      }

      changes.each do |source, change|
        before = home_cost
        expect(home_cost).to eq(before)

        committed_separately { change.call }

        after = home_cost
        expect(after).not_to eq(before), source
        expect(reports_cost).to eq(after), source
      end
    end

    it "adds no queries that grow with the number of paychecks or payrolls" do
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::NullStore.new)
      cost_queries = lambda do
        queries = []
        allow_any_instance_of(Api::V1::Client::ReportsController).to receive(:year_payroll_cost).and_wrap_original do |original, *args|
          callback = ->(_name, _start, _finish, _id, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" }
          ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { original.call(*args) }
        end
        home_cost
        queries.size
      end

      paycheck(committed_run(pay_date: Date.new(2026, 4, 18)))
      imported_paycheck(total_payroll_cost: 430.6)
      small = cost_queries.call
      [ Date.new(2026, 5, 2), Date.new(2026, 5, 16) ].each do |pay_date|
        run = committed_run(pay_date: pay_date)
        4.times { paycheck(run, worker: create(:employee, company: company, department: department)) }
      end
      imported_paycheck(total_payroll_cost: 300, pay_date: Date.new(2026, 2, 20), suffix: "b")
      large = cost_queries.call

      expect(small).to be_positive
      expect(large).to eq(small)
    end
  end
end
