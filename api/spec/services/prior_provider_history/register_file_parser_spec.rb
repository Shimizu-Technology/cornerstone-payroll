# frozen_string_literal: true

require "rails_helper"

# p3.04 (#871): reading Register CSVs and QuickBooks Payroll Registers safely.
RSpec.describe PriorProviderHistory::RegisterFileParser do
  def refusal(content, extension, **options)
    parse_register(content, extension, **options)
    raise "expected the register to be refused"
  rescue described_class::Invalid => error
    error
  end

  describe "the Cornerstone Register CSV" do
    it "round-trips the downloadable template with every amount, breakdown and register total" do
      header = CSV.parse_line(PriorProviderHistory::RegisterTemplate.csv)
      expect(header).to eq(PriorProviderHistory::RegisterTemplate::COLUMNS)
      expect(header).to include(*PriorProviderHistory::Amounts::FIELDS, "ssn_last4", "start_date", "end_date", "pay_date", "register_net_pay")

      rows = [
        template_row(name: "Ana Example", ssn: "1111", overrides: {
          "earnings_breakdown" => "Regular: 1800.00; Overtime: 200.00", "provider_payment_reference" => "Check 501",
          "register_gross_pay" => "4000.00", "source_reference" => "Provider register, page 1"
        }),
        template_row(name: "Ben Example", ssn: "2222", overrides: { "register_gross_pay" => "4000.00" })
      ]
      result = parse_register(template_csv(rows), ".csv")

      expect(result.format).to eq(described_class::CORNERSTONE)
      expect(result.present_fields).to match_array(PriorProviderHistory::Amounts::FIELDS)
      expect(result.ssn_column).to be(true)
      expect(result.periods.size).to eq(1)
      period = result.periods.first
      expect([ period.start_date, period.end_date, period.pay_date ]).to eq([ Date.new(2027, 1, 1), Date.new(2027, 1, 14), Date.new(2027, 1, 15) ])
      expect(period.source_reference).to eq("Provider register, page 1")
      expect(period.register_totals).to eq("gross_pay" => "4000.00")
      first = period.rows.first
      expect(first.amounts).to include("gross_pay" => "2000.00", "net_pay" => "1647.00", "loans" => "0.00")
      expect(first.ssn_last4).to eq("1111")
      expect(first.payment_reference).to eq("Check 501")
      expect(first.breakdowns["earnings_breakdown"]).to eq([ { "label" => "Regular", "amount" => "1800.00" }, { "label" => "Overtime", "amount" => "200.00" } ])
    end

    it "keeps blank cells and absent columns missing instead of zero" do
      columns = PriorProviderHistory::RegisterTemplate::COLUMNS - %w[medicare_taxable_wages ssn_last4]
      row = template_row(name: "Ana Example", ssn: "1111", overrides: { "additional_medicare_taxable_wages" => "" })
      result = parse_register(template_csv([ row ], columns: columns), ".csv")

      amounts = result.periods.first.rows.first.amounts
      expect(result.present_fields).not_to include("medicare_taxable_wages")
      expect(amounts).not_to have_key("medicare_taxable_wages")
      expect(amounts.fetch("additional_medicare_taxable_wages")).to be_nil
      expect(result.ssn_column).to be(false)
      expect(result.periods.first.rows.first.ssn_last4).to be_nil
    end

    it "refuses negative, over-precise, malformed and formula-like amounts and dates, listing each row" do
      rows = [
        template_row(name: "Ana Example", ssn: "1111", overrides: { "gross_pay" => "-2000.00" }),
        template_row(name: "Ben Example", ssn: "2222", overrides: { "net_pay" => "1647.001" }),
        template_row(name: "Cy Example", ssn: "3333", overrides: { "federal_income_tax" => "=1+1" }),
        template_row(name: "Di Example", ssn: "4444", pay_date: "2027-02-30"),
        template_row(name: "Ed Example", ssn: "123456789"),
        template_row(name: "Fay Example", ssn: "5555", overrides: { "medicare_tax" => "@SUM(A1)" })
      ]
      error = refusal(template_csv(rows), ".csv")

      expect(error.message).to start_with("6 problems in the register file")
      expect(error.problems).to include(
        "Row 2 gross_pay is negative; enter amounts as positive numbers",
        "Row 3 net_pay has more than two decimal places",
        "Row 4 federal_income_tax looks like a formula. Enter a plain amount like 1234.56",
        "Row 5 pay_date isn't a date like 2026-01-15 or 01/15/2026 (2027-02-30)",
        "Row 6 ssn_last4 must be the last four digits of the SSN (keep any leading zero)",
        "Row 7 medicare_tax looks like a formula. Enter a plain amount like 1234.56"
      )
      # A full SSN is never echoed back.
      expect(error.problems.join).not_to include("123456789")
    end

    it "neutralizes formula-like text in names, references and breakdown labels" do
      row = template_row(name: "=HYPERLINK(\"x\")", ssn: "1111", overrides: {
        "source_reference" => "+cmd page 1", "provider_payment_reference" => "@check", "earnings_breakdown" => "-Bonus: 2000.00"
      })
      period = parse_register(template_csv([ row ]), ".csv").periods.first

      check = period.rows.first
      expect(check.source_name).to eq("=HYPERLINK(\"x\")")
      expect(described_class.neutralize(check.source_name)).to eq("'=HYPERLINK(\"x\")")
      expect(check.breakdowns["earnings_breakdown"]).to eq([ { "label" => "'-Bonus", "amount" => "2000.00" } ])
      expect(described_class.neutralize(period.source_reference)).to eq("'+cmd page 1")
      expect(described_class.neutralize(check.payment_reference)).to eq("'@check")
    end

    it "refuses register totals that disagree within a pay period" do
      rows = [
        template_row(name: "Ana Example", ssn: "1111", overrides: { "register_net_pay" => "3294.00" }),
        template_row(name: "Ben Example", ssn: "2222", overrides: { "register_net_pay" => "3294.01" })
      ]
      error = refusal(template_csv(rows), ".csv")
      expect(error.problems).to include(a_string_including("rows give different register_net_pay values (3294.00 and 3294.01)"))
    end
  end

  describe "a QuickBooks Payroll Register" do
    it "reads the CSV export: withheld amounts as positive, breakdowns, and a Total row that ties" do
      result = parse_register(quickbooks_csv([ "Example, Ana", "Example, Ben" ]), ".csv")

      expect(result.format).to eq(described_class::QUICKBOOKS)
      expect(result.file_totals).to include("gross_pay" => "4000.00", "net_pay" => "3294.00", "federal_income_tax" => "400.00", "employer_taxes" => "306.00")
      row = result.periods.first.rows.first
      expect(row.source_name).to eq("Example, Ana")
      expect(row.amounts).to include("gross_pay" => "2000.00", "federal_income_tax" => "200.00", "social_security_tax" => "124.00", "net_pay" => "1647.00")
      expect(row.breakdowns["earnings_breakdown"]).to eq([ { "label" => "Regular", "amount" => "2000.00" } ])
      # QuickBooks exports carry no SSN last four and no taxable wage bases.
      expect(result.ssn_column).to be(false)
      expect(PriorProviderHistory::Amounts::FIELDS - result.present_fields).to include(
        "fit_taxable_wages", "social_security_taxable_wages", "medicare_taxable_wages", "additional_medicare_taxable_wages", "reported_tips"
      )
    end

    it "reads the XLSX export through SafeXlsx with exact amounts" do
      result = parse_register(quickbooks_xlsx([ "Example, Ana", "Example, Ben" ]), ".xlsx")

      expect(result.format).to eq(described_class::QUICKBOOKS)
      expect(result.periods.first.pay_date).to eq(Date.new(2027, 1, 15))
      expect(result.periods.first.rows.map { |row| row.amounts["net_pay"] }).to eq(%w[1647.00 1647.00])
      expect(result.file_totals["net_pay"]).to eq("3294.00")
    end

    it "refuses a Total row one cent away from its paycheck rows" do
      error = refusal(quickbooks_csv([ "Example, Ana", "Example, Ben" ], total: :off_by_a_cent), ".csv")
      expect(error.message).to start_with("The register’s Total row doesn’t match its paycheck rows")
      expect(error.problems).to eq([ "Net pay: Total row 3293.99, paycheck rows 3294.00 (difference -0.01)" ])
    end

    it "refuses a formula cell in a paycheck row of a workbook" do
      error = refusal(quickbooks_xlsx([ "Example, Ana", "Example, Ben" ], formula_cell: 4), ".xlsx")
      expect(error.problems).to include("Row 5 Gross pay - total has a formula (cell E5). Paste values only and upload again")
    end
  end

  describe "file bounds" do
    it "refuses unsupported extensions, empty and oversized files" do
      expect(refusal("a,b\n", ".txt").message).to eq("Upload the register as a .csv or .xlsx file")
      expect(refusal("", ".csv").message).to eq("The register file is empty")
      expect(refusal("a" * (5.megabytes + 1), ".csv").message).to eq("Register files must be 5 MB or smaller")
    end

    it "refuses non-UTF-8 text, binary content and workbooks posing as CSV" do
      expect(refusal("employee_name,pay_date\nJos\xE9,2027-01-15\n".b, ".csv").message).to include("Save it as “CSV UTF-8”")
      expect(refusal("employee_name,pay_date\n\u0001\u0002,2027-01-15\n", ".csv").message).to include("binary or control characters")
      expect(refusal(quickbooks_xlsx([ "Example, Ana" ]), ".csv").message).to include("This file is a workbook")
      expect(refusal("employee_name,pay_date\n", ".xlsx").message).to include("isn't an .xlsx workbook")
    end

    it "refuses a zip bomb before Roo reads it" do
      error = refusal(zip_bomb_xlsx, ".xlsx")
      expect(error.message).to start_with("The workbook couldn't be read safely")
    end

    it "refuses more paycheck rows than one history can hold" do
      rows = Array.new(PriorProviderHistory::SourceAdapter::MAX_PAYCHECKS + 1) { |index| template_row(name: "Worker #{index}", ssn: "1111") }
      expect(refusal(template_csv(rows), ".csv").message).to eq("The register has 2001 paycheck rows; import at most 2000 at a time")
    end

    it "refuses an unrecognized layout" do
      expect(refusal("name,amount\nAna,1\n", ".csv").message).to start_with("This file isn't a Cornerstone Register CSV or a QuickBooks Payroll Register")
    end
  end
end
