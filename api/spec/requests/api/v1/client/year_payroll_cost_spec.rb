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
    allow_any_instance_of(Api::V1::Client::ReportsController).to receive(:current_user).and_return(user)
    allow_any_instance_of(Api::V1::Client::ReportsController).to receive(:current_company_id).and_return(company_for_request.id)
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
