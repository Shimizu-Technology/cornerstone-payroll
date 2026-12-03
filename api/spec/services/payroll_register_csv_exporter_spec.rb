# frozen_string_literal: true

require "rails_helper"
require "bigdecimal"

RSpec.describe PayrollRegisterCsvExporter do
  it "appends an approval column without shifting existing columns" do
    ordinary = CSV.parse(described_class.new(report_data).generate, headers: true)
    report_data[:pay_period][:approval_marker] = "Override"
    overridden = CSV.parse(described_class.new(report_data).generate, headers: true)

    expect(overridden.headers.last).to eq("Approval")
    expect(ordinary.headers).to eq(overridden.headers)
    expect(ordinary.map { |row| row["Approval"] }).to all(be_nil)
    expect(overridden.map { |row| row["Approval"] }).to all(eq("Override"))
    expect(overridden.map { |row| row.fields[0...-1] }).to eq(ordinary.map { |row| row.fields[0...-1] })
  end

  let(:report_data) do
    {
      type: "payroll_register",
      meta: { generated_at: "2025-03-20T10:00:00Z" },
      pay_period: {
        id: 42,
        start_date: "2025-03-01",
        end_date: "2025-03-14",
        pay_date: "2025-03-19",
        status: "committed"
      },
      summary: {
        employee_count: 2,
        total_hours: 80.0,
        total_overtime_hours: 5.0,
        total_gross: 5000.00,
        total_withholding: 350.00,
        total_social_security: 310.00,
        total_medicare: 72.50,
        total_reported_tips: 100.00,
        total_tips_paid_out: 80.00,
        total_bonus: 25.00,
        total_custom_earnings: 60.00,
        total_custom_deductions: 30.00,
        total_non_taxable_pay: 40.00,
        total_additional_withholding: 15.00,
        total_employer_social_security: 310.00,
        total_employer_medicare: 72.50,
        total_traditional_retirement: 125.00,
        total_roth_retirement: 75.00,
        total_employer_traditional_retirement: 30.00,
        total_employer_roth_retirement: 20.00,
        total_employer_retirement: 50.00,
        total_straight_loan_deductions: BigDecimal("5.00"),
        total_installment_loan_payments: BigDecimal("15.00"),
        total_loan_payments: 20.00,
        total_employer_contributions: BigDecimal("50.00"),
        total_employer_payroll_cost: BigDecimal("5432.50"),
        total_retirement: 200.00,
        total_deductions: 932.50,
        total_net: 4067.50
      },
      employees: [
        {
          employee_id: 1,
          employee_name: "Alice Terlaje",
          employment_type: "hourly",
          pay_rate: 20.00,
          hours_worked: 80.0,
          overtime_hours: 5.0,
          reported_tips: 40.00,
          tips_paid_out: 30.00,
          bonus: 10.00,
          custom_earnings_total: 20.00,
          custom_deductions_total: 10.00,
          non_taxable_pay: 15.00,
          gross_pay: 1950.00,
          withholding_tax: 140.00,
          additional_withholding: 5.00,
          social_security_tax: 120.90,
          medicare_tax: 28.28,
          employer_social_security_tax: 120.00,
          employer_medicare_tax: 28.28,
          retirement_payment: 78.00,
          roth_retirement_payment: 30.00,
          employer_retirement_match: 10.00,
          employer_roth_retirement_match: 8.00,
          loan_deduction: BigDecimal("5.00"),
          loan_payment: 5.00,
          straight_loan_deduction: BigDecimal("5.00"),
          installment_loan_payment: BigDecimal("0.00"),
          employer_contributions_total: BigDecimal("18.00"),
          employer_payroll_cost: BigDecimal("2116.28"),
          total_deductions: 367.18,
          net_pay: 1582.82,
          check_number: "10001"
        },
        {
          employee_id: 2,
          employee_name: "Bob Meno",
          employment_type: "salary",
          pay_rate: 75_000.00,
          hours_worked: nil,
          overtime_hours: nil,
          reported_tips: 60.00,
          tips_paid_out: 50.00,
          bonus: 15.00,
          custom_earnings_total: 40.00,
          custom_deductions_total: 20.00,
          non_taxable_pay: 25.00,
          gross_pay: 3050.00,
          withholding_tax: 210.00,
          additional_withholding: 10.00,
          social_security_tax: 189.10,
          medicare_tax: 44.22,
          employer_social_security_tax: 190.00,
          employer_medicare_tax: 44.22,
          retirement_payment: 122.00,
          roth_retirement_payment: 45.00,
          employer_retirement_match: 20.00,
          employer_roth_retirement_match: 12.00,
          loan_deduction: BigDecimal("0.00"),
          loan_payment: 15.00,
          straight_loan_deduction: BigDecimal("0.00"),
          installment_loan_payment: BigDecimal("15.00"),
          employer_contributions_total: BigDecimal("32.00"),
          employer_payroll_cost: BigDecimal("3316.22"),
          total_deductions: 565.32,
          net_pay: 2484.68,
          check_number: "10002"
        }
      ]
    }
  end

  subject(:exporter) { described_class.new(report_data) }

  describe "#generate" do
    it "returns a String" do
      expect(exporter.generate).to be_a(String)
    end

    it "starts with the header row containing expected columns" do
      first_line = exporter.generate.lines.first.chomp
      expect(first_line).to include("Employee Name")
      expect(first_line).to include("Gross Pay")
      expect(first_line).to include("Net Pay")
      expect(first_line).to include("Check Number")
    end

    it "includes both employee rows" do
      csv = exporter.generate
      expect(csv).to include("Alice Terlaje")
      expect(csv).to include("Bob Meno")
    end

    it "formats currency values with two decimal places" do
      csv = exporter.generate
      expect(csv).to include("1950.00")
      expect(csv).to include("1582.82")
    end

    it "includes a TOTALS summary row" do
      csv = exporter.generate
      expect(csv).to include("TOTALS")
      expect(csv).to include("5000.00")
    end

    it "includes employee count in TOTALS row" do
      csv = exporter.generate
      expect(csv).to include("2 employees")
    end

    it "includes contractor payroll field columns and amounts" do
      report_data[:contractors] = [
        {
          employee_id: 3,
          employee_name: "Carl Contractor",
          employment_type: "contractor",
          gross_pay: 600.00,
          total_deductions: 25.00,
          net_pay: 575.00,
          payroll_field_entries: [
            { label: "Contractor Rent", tax_treatment: "post_tax_deduction", amount: 25.00 }
          ]
        }
      ]

      rows = CSV.parse(exporter.generate, headers: true)

      header = "Payroll Field - Contractor Rent (Post tax deduction; in deductions)"
      expect(rows.headers).to include(header)
      expect(rows.find { |row| row["Employee Name"] == "Carl Contractor" }[header]).to eq("25.00")
      expect(rows.find { |row| row["Employee Name"] == "Alice Terlaje" }[header]).to eq("")
      expect(rows[-1]["Gross Pay"]).to eq("5600.00")
      expect(rows[-1]["Total Deductions"]).to eq("957.50")
      expect(rows[-1]["Net Pay"]).to eq("4642.50")
      expect(rows[-1][header]).to eq("25.00")
    end

    it "keeps assigned zero payroll fields distinct from fields that are not assigned" do
      report_data[:employees].first[:payroll_field_entries] = [
        {
          label: "Shift Bonus",
          kind: "addition",
          tax_treatment: "taxable_addition",
          amount: 0,
          active: true
        }
      ]

      rows = CSV.parse(exporter.generate, headers: true)
      header = "Payroll Field - Shift Bonus (Taxable addition; in gross)"

      expect(rows.find { |row| row["Employee Name"] == "Alice Terlaje" }[header]).to eq("0.00")
      expect(rows.find { |row| row["Employee Name"] == "Bob Meno" }[header]).to eq("")
    end

    it "keeps configured fields with the same name in separate columns" do
      report_data[:employees].first[:payroll_field_entries] = [
        { payroll_field_definition_id: 58, label: "Bonus", kind: "addition", tax_treatment: "taxable_addition", amount: 12.50 },
        { payroll_field_definition_id: 59, label: "Bonus", kind: "addition", tax_treatment: "taxable_addition", amount: 7.25 }
      ]

      rows = CSV.parse(exporter.generate, headers: true)
      first = rows.headers.find { |header| header.include?("field #58") }
      second = rows.headers.find { |header| header.include?("field #59") }

      expect(first).not_to be_nil
      expect(second).not_to be_nil
      expect(rows.first[first]).to eq("12.50")
      expect(rows.first[second]).to eq("7.25")
      expect(rows[-1][first]).to eq("12.50")
      expect(rows[-1][second]).to eq("7.25")
    end

    it "labels every rehearsal CSV row as test-only" do
      report_data[:meta][:provisional] = true
      report_data[:meta][:payroll_status_note] = "TEST ONLY — calculated rehearsal payroll, not committed or paid"

      rows = CSV.parse(exporter.generate, headers: true)

      expect(exporter.filename).to start_with("test_only_payroll_register_")
      expect(rows.headers.first).to eq("Payroll Status")
      expect(rows.map { |row| row["Payroll Status"] }.uniq).to eq([ report_data[:meta][:payroll_status_note] ])
      expect(rows.map(&:fields)).to all(satisfy { |fields| fields.length == rows.headers.length })
    end

    it "exports source-aware adjustment columns and reconciled totals" do
      report_data[:employees].first[:payroll_adjustments] = [
        { label: "Employee Loan", treatment: "post_tax_deduction", source: "employee_default", amount: 50.00 }
      ]
      report_data[:employees].last[:payroll_adjustments] = [
        { label: "Employee Loan", treatment: "post_tax_deduction", source: "manual", amount: 25.00 }
      ]

      rows = CSV.parse(exporter.generate, headers: true)
      recurring_header = "Payroll Adjustment - Employee Loan (Post tax deduction; employee setup snapshot)"
      manual_header = "Payroll Adjustment - Employee Loan (Post tax deduction; manual pay-period entry)"

      expect(rows.headers).to include(recurring_header, manual_header)
      expect(rows.find { |row| row["Employee Name"] == "Alice Terlaje" }[recurring_header]).to eq("50.00")
      expect(rows.find { |row| row["Employee Name"] == "Bob Meno" }[manual_header]).to eq("25.00")
      expect(rows[-1][recurring_header]).to eq("50.00")
      expect(rows[-1][manual_header]).to eq("25.00")
    end

    it "keeps the TOTALS row aligned with the headers" do
      rows = CSV.parse(exporter.generate, headers: true)
      totals = rows[-1]

      expect(totals.fields.length).to eq(rows.headers.length)
      expect(totals["Regular Hours"]).to eq("80.0")
      expect(totals["Overtime Hours"]).to eq("5.0")
      expect(totals["Reported Tips"]).to eq("100.00")
      expect(totals["PTO Hours"]).to eq("0.0")
      expect(totals["401(k)"]).to eq("200.00")
      expect(totals["Roth 401(k)"]).to eq("75.00")
      expect(totals["Employer Match"]).to eq("30.00")
      expect(totals["Employer Roth Match"]).to eq("20.00")
      expect(totals["Straight Loan (One-Time)"]).to eq("5.00")
      expect(totals["Installment Loan (Recurring)"]).to eq("15.00")
      expect(totals["Employer Contributions"]).to eq("50.00")
      expect(totals["Employer Payroll Cost"]).to eq("5432.50")
      expect(totals["Custom Deductions"]).to eq("30.00")
      expect(totals["Total Deductions"]).to eq("932.50")
      expect(totals["Net Pay"]).to eq("4067.50")
      expect(totals["Check Number"]).to eq("")
    end

    it "distinguishes base FIT, additional FIT, combined hours, and salary rate units" do
      report_data[:employees].last[:salary_type] = "annual"
      rows = CSV.parse(exporter.generate, headers: true)
      expect(rows.first["Base Guam income tax withheld"]).to eq("140.00")
      expect(rows.first["Additional Guam income tax (W-4 4c)"]).to eq("5.00")
      expect(rows.first["Total Guam income tax withheld"]).to eq("145.00")
      expect(rows.first["Combined Hours"]).to eq("85.0")
      expect(rows.first["Rate Basis"]).to include("USD/hour", "primary rate")
      expect(rows[1]["Rate Basis"]).to eq("USD/year (annual salary)")
      expect(rows[-1]["Total Guam income tax withheld"]).to eq("365.00")
      expect(rows[-1]["Combined Hours"]).to eq("85.0")
    end

    it "prefers row combined_hours when present for both worker rows and summary totals" do
      report_data[:employees].first.merge!(
        hours_worked: 36.0,
        overtime_hours: 5.0,
        holiday_hours: 2.0,
        pto_hours: 0.0,
        combined_hours: 45.0
      )
      report_data[:employees].last[:combined_hours] = 0.0

      rows = CSV.parse(exporter.generate, headers: true)

      expect(rows.first["Combined Hours"]).to eq("45.0")
      expect(rows[1]["Combined Hours"]).to eq("0.0")
      expect(rows[-1]["Combined Hours"]).to eq("45.0")
    end

    it "handles nil hours gracefully (salary employee)" do
      csv = exporter.generate
      expect { exporter.generate }.not_to raise_error
      # nil becomes 0.0
      expect(csv).to include("0.0")
    end

    it "sanitizes CSV formula injection in employee names" do
      report_data[:employees].first[:employee_name] = "=HYPERLINK(\"http://evil\")"
      csv = exporter.generate
      expect(csv).to include("'=HYPERLINK")
    end

    it "sanitizes CSV formula injection in check numbers" do
      report_data[:employees].first[:check_number] = "+12345"
      csv = exporter.generate
      expect(csv).to include("'+12345")
    end

    it "handles nil employees array without raising" do
      report_data[:employees] = nil
      expect { exporter.generate }.not_to raise_error
    end

    it "handles nil summary without raising" do
      report_data[:summary] = nil
      expect { exporter.generate }.not_to raise_error
    end
  end

  describe "#filename" do
    it "includes pay period date range" do
      expect(exporter.filename).to eq("payroll_register_2025-03-01_to_2025-03-14.csv")
    end

    it "falls back to unknown_period when dates are missing" do
      report_data[:pay_period] = {}
      expect(exporter.filename).to eq("payroll_register_unknown_period.csv")
    end
  end
end
