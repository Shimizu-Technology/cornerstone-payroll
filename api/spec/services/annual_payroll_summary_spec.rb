# frozen_string_literal: true

require "rails_helper"

RSpec.describe AnnualPayrollSummary do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }
  let(:user) { create(:user, company: company, role: "admin") }

  it "includes both a direct loan and a separately itemized loan in after-tax totals" do
    period = create(:pay_period, :committed, company: company)
    item = create(:payroll_item, company: company, employee: employee, pay_period: period,
      loan_deduction: BigDecimal("300.00"), loan_payment: BigDecimal("550.00"))
    type = DeductionType.create!(company: company, name: "Loan - Devon Holbrook",
      category: "post_tax", sub_category: "loan", active: true)
    item.payroll_item_deductions.create!(deduction_type: type, category: "post_tax", amount: BigDecimal("250"),
      label: type.name)

    expect(described_class.new(company: company).send(:native_itemized_or_legacy_post_tax, item)).to eq(BigDecimal("550.00"))
  end

  def historical_paycheck(status:, suffix:, year:, employee:, gross_pay:, net_pay:, period_type: "regular")
    batch = create(
      :historical_import_batch,
      company: company,
      status: status,
      source_label: "QuickBooks #{suffix}",
      bundle_digest: Digest::SHA256.hexdigest("annual-summary-#{suffix}")
    )
    batch.update_columns(locked_at: Time.current, locked_by_id: user.id) if status == "locked"
    pay_date = Date.new(year, 6, 15)
    period = HistoricalPayPeriod.create!(
      historical_import_batch: batch,
      company: company,
      external_key: "period-#{suffix}",
      source_label: "Payroll #{suffix}",
      start_date: pay_date - 13.days,
      end_date: pay_date - 5.days,
      pay_date: pay_date,
      period_type: period_type,
      paycheck_count: 1,
      totals: { "gross_pay" => gross_pay.to_s, "net_pay" => net_pay.to_s }
    )
    worker = create(
      :historical_worker,
      historical_import_batch: batch,
      company: company,
      employee: employee,
      external_key: "worker-#{suffix}",
      source_name: employee&.full_name || "Unlinked Worker",
      mapping_status: employee ? "exact_match" : "archive_only"
    )
    paycheck = HistoricalPaycheck.create!(
      historical_import_batch: batch,
      historical_pay_period: period,
      historical_worker: worker,
      company: company,
      employee: employee,
      external_key: "paycheck-#{suffix}",
      source_employee_name: employee&.full_name || "Unlinked Worker",
      source_row_number: 1,
      source_status: period_type == "opening_summary" ? "historical_summary" : "paid",
      reconciliation_status: employee ? (period_type == "opening_summary" ? "opening_summary" : "matched") : "unmatched",
      period_start: period.start_date,
      period_end: period.end_date,
      pay_date: pay_date,
      hours_total: 40,
      gross_pay: gross_pay,
      adjusted_gross: gross_pay - 20,
      pretax_deductions: 20,
      employee_taxes: 100,
      federal_income_tax: 40,
      social_security_tax: 50,
      medicare_tax: 10,
      after_tax_deductions: 30,
      net_pay: net_pay,
      employer_taxes: 38,
      employer_contributions: 15,
      total_payroll_cost: gross_pay + 53
    )
    [ batch, period, paycheck ]
  end

  it "separates imported paycheck counts from opening-summary records" do
    historical_paycheck(
      status: "locked", suffix: "regular-count", year: 2025, employee: employee, gross_pay: 500, net_pay: 350
    )
    historical_paycheck(
      status: "locked", suffix: "opening-count", year: 2025, employee: employee, gross_pay: 200, net_pay: 120,
      period_type: "opening_summary"
    )

    report = described_class.new(company: company).call
    year = report.fetch(:years).sole

    expect(year).to include(
      payroll_count: 1,
      paycheck_count: 1,
      quickbooks_payroll_count: 1,
      quickbooks_paycheck_count: 1,
      quickbooks_record_count: 2,
      opening_summary_count: 1
    )
    expect(report.fetch(:totals)).to include(
      paycheck_count: 1,
      quickbooks_paycheck_count: 1,
      quickbooks_record_count: 2,
      opening_summary_count: 1
    )
  end

  it "breaks locked QuickBooks and committed Cornerstone payroll totals out by year" do
    native_period = create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 7, 1))
    native_item = create(
      :payroll_item,
      company: company,
      employee: employee,
      pay_period: native_period,
      hours_worked: 80,
      gross_pay: 1_000,
      non_taxable_pay: 25,
      withholding_tax: 100,
      additional_withholding: 10,
      social_security_tax: 62,
      medicare_tax: 14.50,
      additional_medicare_tax: 1,
      retirement_payment: 50,
      roth_retirement_payment: 25,
      custom_deductions: [ { "label" => "Allotment", "amount" => 10 } ],
      total_deductions: 321.50,
      net_pay: 703.50,
      employer_social_security_tax: 62,
      employer_medicare_tax: 14.50,
      employer_retirement_match: 40
    )
    pre_tax = persist_legacy_configuration(DeductionType, company: company, category: "pre_tax", name: "Health", active: true)
    loan = DeductionType.create!(company: company, category: "post_tax", sub_category: "loan", name: "Loan", active: true)
    # The calculator's copy of the 40.00 match, recorded as a copy: counted once.
    employer_match = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "retirement",
      name: "401(k) Employer Match", active: true)
    native_item.update_columns(calculation_context_snapshot: { "built_in_employer_match_mirrors" => {
      "version" => 1, "sources" => { "employer_retirement_match" => employer_match.id }
    } })
    PayrollItemDeduction.create!(payroll_item: native_item, deduction_type: pre_tax, category: "pre_tax", label: "Health", amount: 20)
    PayrollItemDeduction.create!(payroll_item: native_item, deduction_type: loan, category: "post_tax", label: "Loan", amount: 30)
    PayrollItemDeduction.create!(payroll_item: native_item, deduction_type: employer_match, category: "employer_contribution",
      label: "401(k) Employer Match", amount: 40)

    _batch, _period, imported = historical_paycheck(
      status: "locked", suffix: "linked-2025", year: 2025, employee: employee, gross_pay: 500, net_pay: 350
    )
    historical_paycheck(status: "locked", suffix: "unlinked-2025", year: 2025, employee: nil, gross_pay: 250, net_pay: 180)
    historical_paycheck(status: "previewed", suffix: "preview-2024", year: 2024, employee: employee, gross_pay: 9_999, net_pay: 8_000)
    HistoricalPaycheckAdjustment.create!(
      company: company,
      historical_paycheck: imported,
      created_by: user,
      kind: "correction",
      effective_pay_date: imported.pay_date,
      filing_year: 2025,
      filing_quarter: 2,
      reason: "Correct source evidence after review",
      idempotency_key: "annual-summary-adjustment-#{company.id}",
      hours_total: 2,
      gross_pay: 100,
      adjusted_gross: 95,
      pretax_deductions: 5,
      pretax_deduction_breakdown: [ { "label" => "Health", "amount" => "5" } ],
      employee_taxes: 10,
      federal_income_tax: 10,
      employee_tax_breakdown: [ { "label" => "FIT", "amount" => "10" } ],
      after_tax_deductions: 10,
      after_tax_deduction_breakdown: [ { "label" => "Loan", "amount" => "10" } ],
      net_pay: 75,
      employer_taxes: 7,
      employer_tax_breakdown: [ { "label" => "Employer FICA", "amount" => "7" } ],
      employer_contributions: 5,
      employer_contribution_breakdown: [ { "label" => "Match", "amount" => "5" } ],
      total_payroll_cost: 112
    )

    report = described_class.new(company: company).call

    expect(report[:years].pluck(:year)).to eq([ 2026, 2025 ])
    native = report[:years].first
    expect(native).to include(
      payroll_count: 1,
      paycheck_count: 1,
      employee_count: 1,
      cornerstone_payroll_count: 1,
      quickbooks_payroll_count: 0,
      gross_pay: 1_000.0,
      non_taxable_pay: 25.0,
      adjusted_gross: 930.0,
      pretax_deductions: 70.0,
      employee_taxes: 186.5,
      after_tax_deductions: 65.0,
      net_pay: 703.5,
      employer_taxes: 76.5,
      employer_contributions: 40.0,
      total_payroll_cost: 1_141.5
    )

    imported_year = report[:years].second
    expect(imported_year).to include(
      quickbooks_payroll_count: 1,
      quickbooks_paycheck_count: 1,
      adjustment_count: 1,
      excluded_unlinked_paycheck_count: 1,
      excluded_unlinked_gross_pay: 250.0,
      hours: 42.0,
      gross_pay: 600.0,
      adjusted_gross: 575.0,
      pretax_deductions: 25.0,
      employee_taxes: 110.0,
      after_tax_deductions: 40.0,
      net_pay: 425.0,
      employer_taxes: 45.0,
      employer_contributions: 20.0,
      total_payroll_cost: 665.0
    )
    expect(report[:totals]).to include(
      year_count: 2,
      employee_count: 1,
      gross_pay: 1_600.0,
      net_pay: 1_128.5,
      total_payroll_cost: 1_806.5,
      excluded_unlinked_paycheck_count: 1
    )
    expect(report[:source_statement]).to include("never rewrite the source")
  end

  it "reconciles corrective paycheck deltas when component rows are intentionally absent" do
    original_period = create(:pay_period, company: company, pay_date: Date.new(2026, 6, 1))
    original_item = create(:payroll_item, company: company, employee: employee, pay_period: original_period)
    correction_period = create(
      :pay_period,
      :committed,
      company: company,
      cycle: "supplemental",
      run_purpose: "correction",
      corrects_pay_period: original_period,
      pay_date: Date.new(2026, 7, 1)
    )
    create(
      :payroll_item,
      company: company,
      employee: employee,
      pay_period: correction_period,
      correction_for_payroll_item: original_item,
      gross_pay: 100,
      retirement_payment: 5,
      withholding_tax: 10,
      total_deductions: 25,
      net_pay: 95,
      non_taxable_pay: 0
    )

    year = described_class.new(company: company).call.fetch(:years).sole

    expect(year).to include(
      gross_pay: 100.0,
      non_taxable_pay: 20.0,
      pretax_deductions: 5.0,
      employee_taxes: 10.0,
      after_tax_deductions: 10.0,
      net_pay: 95.0
    )
    reconciled_net = year[:gross_pay] + year[:non_taxable_pay] - year[:pretax_deductions] -
      year[:employee_taxes] - year[:after_tax_deductions]
    expect(reconciled_net).to eq(year[:net_pay])
  end

  describe "employer contributions" do
    let(:run) { create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 7, 1)) }
    let(:item) do
      create(:payroll_item, company: company, employee: employee, pay_period: run, gross_pay: 1_000, net_pay: 800,
        employer_social_security_tax: 62, employer_medicare_tax: 14.5, employer_retirement_match: 25)
    end

    def year_row
      described_class.new(company: company).call.fetch(:years).sole
    end

    it "counts the retirement match next to another employer contribution, and a contribution field with no copy" do
      health = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "benefit", name: "Employer health", active: true)
      PayrollItemDeduction.create!(payroll_item: item, deduction_type: health, category: "employer_contribution", label: "Employer health", amount: 100)
      hsa = create(:payroll_field_definition, :employer_contribution, company: company, name: "Employer HSA")
      create(:payroll_item_field_entry, payroll_item: item, payroll_field_definition: hsa, amount: 30)

      expect(year_row).to include(employer_contributions: 155.0, total_payroll_cost: 1_231.5)
      expect(year_row[:employer_contributions]).to eq(PayrollRunTotals.call(run).fetch("employer_contributions").to_f)
    end

    # An older paycheck whose "401(k) Employer Match" row has no record of
    # being the calculator's copy of the match: the payday page can't tell
    # whether it's the same money, so the year keeps its earlier figure.
    it "keeps the earlier figure for a paycheck whose match copy can't be told apart" do
      match = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "retirement",
        name: "401(k) Employer Match", active: true)
      PayrollItemDeduction.create!(payroll_item: item, deduction_type: match, category: "employer_contribution",
        label: "401(k) Employer Match", amount: 25)
      expect { PayrollRunTotals.call(run) }.to raise_error(PayrollComponentMirrors::AmbiguousHistoryError)

      expect(year_row).to include(employer_contributions: 25.0, total_payroll_cost: 1_101.5)
    end

    it "reads older runs' postings once for the year, not once per paycheck" do
      match = DeductionType.create!(company: company, category: "employer_contribution", sub_category: "retirement",
        name: "401(k) Employer Match", active: true)
      runs = [ run, create(:pay_period, :committed, company: company, pay_date: Date.new(2026, 7, 15)) ]
      runs.each do |pay_run|
        2.times do
          # A saved calculation old enough that the postings decide whether the row is the match's copy.
          snapshot = { "version" => PayrollCalculationContext::VERSION, "employee_deductions" => [], "payroll_field_assignments" => [],
            "employee" => PayrollCalculationContext::REQUIRED_FOR_CORRECTION.index_with { nil } }
          paycheck = create(:payroll_item, company: company, employee: create(:employee, company: company), pay_period: pay_run,
            gross_pay: 1_000, net_pay: 800, employer_retirement_match: 25, calculation_context_snapshot: snapshot)
          PayrollItemDeduction.create!(payroll_item: paycheck, deduction_type: match, category: "employer_contribution",
            label: "401(k) Employer Match", amount: 25)
        end
      end
      allow(PayrollLegacyEmployerComponents).to receive(:eligible?).and_call_original
      posting_reads = 0
      callback = lambda do |_name, _start, _finish, _id, payload|
        posting_reads += 1 if payload[:name] != "SCHEMA" && payload[:sql].include?("payroll_liability_postings")
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { year_row }

      expect(PayrollLegacyEmployerComponents).to have_received(:eligible?).at_least(4).times
      expect(posting_reads).to eq(1)
    end
  end

  it "returns a stable empty report when no payroll is available" do
    report = described_class.new(company: company).call

    expect(report[:years]).to eq([])
    expect(report[:totals]).to include(year_count: 0, payroll_count: 0, paycheck_count: 0, employee_count: 0)
    expect(report[:totals][:gross_pay]).to eq(0.0)
  end
end
