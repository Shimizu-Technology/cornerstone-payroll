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

    it "neutralizes formula-like text the same way as the template, including after leading spaces" do
      expect(PriorProviderHistory::SpreadsheetText.neutralize("  =cmd")).to eq("'  =cmd")
      expect(PriorProviderHistory::SpreadsheetText.neutralize("\t1")).to eq("'\t1")
      expect(PriorProviderHistory::RegisterTemplate.safe_cell("-1")).to eq("'-1")
      expect(described_class.neutralize("Avery")).to eq("Avery")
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

  describe "Register CSV register totals" do
    it "refuses a register total one cent away from all of its paycheck rows" do
      rows = [
        template_row(name: "Ana Example", ssn: "1111", overrides: { "register_net_pay" => "3294.01", "register_deductions" => "0.00" }),
        template_row(name: "Ben Example", ssn: "2222", overrides: { "register_net_pay" => "3294.01" })
      ]
      error = refusal(template_csv(rows), ".csv")
      expect(error.message).to start_with("The register totals don’t match their paycheck rows")
      expect(error.problems).to eq([ "Pay date 2027-01-15: register_net_pay 3294.01, paycheck rows 3294.00 (difference +0.01)" ])
    end

    it "reports a total as unchecked, never matching, while a paycheck leaves its amount blank" do
      rows = [
        template_row(name: "Ana Example", ssn: "1111", overrides: { "register_gross_pay" => "4000.00", "register_employer_taxes" => "306.00", "employer_medicare_tax" => "" }),
        template_row(name: "Ben Example", ssn: "2222")
      ]
      tieout = parse_register(template_csv(rows), ".csv").tieout
      expect(tieout.source).to eq("register_columns")
      expect(tieout.checked).to eq([ { "pay_date" => "2027-01-15", "field" => "gross_pay" } ])
      expect(tieout.unchecked).to eq([ { "pay_date" => "2027-01-15", "field" => "employer_taxes", "reason" => "blank_paychecks" } ])
    end
  end

  describe "a QuickBooks Payroll Register" do
    it "reads the CSV export: withheld amounts as positive, breakdowns, and a Total row that ties" do
      result = parse_register(quickbooks_csv([ "Example, Ana", "Example, Ben" ]), ".csv")

      expect(result.format).to eq(described_class::QUICKBOOKS)
      expect(result.tieout.source).to eq("total_row")
      expect(result.tieout.unchecked).to eq([])
      expect(result.tieout.checked.map { |entry| entry["field"] }).to include("gross_pay", "net_pay", "federal_income_tax", "employer_social_security_tax")
      expect(result.tieout.register_totals).to include("gross_pay" => "4000.00", "net_pay" => "3294.00", "federal_income_tax" => "400.00", "employer_taxes" => "306.00", "deductions" => "0.00")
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
      expect(result.tieout.register_totals["net_pay"]).to eq("3294.00")
    end

    it "refuses a Total row one cent away from its paycheck rows" do
      error = refusal(quickbooks_csv([ "Example, Ana", "Example, Ben" ], total: :off_by_a_cent), ".csv")
      expect(error.message).to start_with("The register’s Total row doesn’t match its paycheck rows")
      expect(error.problems).to eq([ "Net pay: Total row 3293.99, paycheck rows 3294.00 (difference -0.01)" ])
    end

    it "ties out the plain-number Total row columns and reports formula and blank ones as unchecked" do
      rows = quickbooks_rows([ "Example, Ana", "Example, Ben" ])
      rows.last[13] = nil
      tieout = parse_register(rows_xlsx(rows, formulas: { [ rows.size - 1, 10 ] => "=SUM(K5:K6)" }), ".xlsx").tieout
      expect(tieout.unchecked).to contain_exactly(
        { "pay_date" => nil, "field" => "net_pay", "reason" => "formula" },
        { "pay_date" => nil, "field" => "employer_contributions", "reason" => "blank_total" }
      )
      expect(tieout.checked.map { |entry| entry["field"] }).to include("gross_pay", "federal_income_tax", "employer_medicare_tax")
      expect(tieout.register_totals.keys).to contain_exactly("gross_pay", "federal_income_tax", "social_security_tax", "medicare_tax", "deductions", "employer_taxes")

      rows.last[4] = "3999.99"
      error = refusal(rows_xlsx(rows, formulas: { [ rows.size - 1, 10 ] => "=SUM(K5:K6)" }), ".xlsx")
      expect(error.problems).to eq([ "Gross pay: Total row 3999.99, paycheck rows 4000.00 (difference -0.01)" ])
    end

    it "checks one side of a pair when the export has only that column" do
      rows = quickbooks_rows([ "Example, Ana" ]).map { |row| row.first(13) }
      rows.each { |row| row.delete_at(9) }
      result = parse_register(rows_csv(rows), ".csv")
      expect(result.present_fields).not_to include("after_tax_deductions", "employer_contributions")
      expect(result.tieout.checked.map { |entry| entry["field"] }).to include("pretax_deductions")
      expect(result.tieout.register_totals).not_to have_key("deductions")

      rows.last[5] = "-0.01"
      expect(refusal(rows_csv(rows), ".csv").problems).to eq([ "Pretax deductions: Total row 0.01, paycheck rows 0.00 (difference +0.01)" ])
    end

    it "refuses paychecks after the Total row, summary rows over 45 days, and rows with amounts but no name" do
      rows = quickbooks_rows([ "Example, Ana" ])
      rows << [ "Example, Ben", "01/31/2027", "01/15/2027 - 01/28/2027", "2000.00", "2000.00" ]
      rows.insert(4, [ "*Worker, Bob", "01/15/2027", "01/01/2026 - 01/14/2027", "100.00", "100.00" ])
      rows.insert(5, [ nil, "01/15/2027", "01/01/2027 - 01/14/2027", "50.00", "50.00" ])
      error = refusal(rows_csv(rows), ".csv")
      expect(error.problems).to contain_exactly(
        a_string_starting_with("Row 5 covers 2026-01-01 to 2027-01-14, more than 45 days: that’s a QuickBooks year-to-date or opening summary"),
        "Row 6 has a pay date or amounts but no employee name",
        "Row 9 comes after the Total row. Export one register with a single Total row and upload it again"
      )
    end

    it "reports an unreadable pay date itself rather than a Total row mismatch" do
      rows = quickbooks_rows([ "Example, Ana", "Example, Ben" ])
      rows[4][1] = "13/45/2027"
      expect(refusal(rows_csv(rows), ".csv").problems).to eq([ "Row 5 Pay date isn't a date like 2026-01-15 or 01/15/2026 (13/45/2027)" ])
    end

    it "refuses formula-like and unanchored Time period text" do
      rows = quickbooks_rows([ "Example, Ana", "Example, Ben" ])
      rows[4][2] = "=HYPERLINK(\"01/01/2027 - 01/14/2027\")"
      rows[5][2] = "paid 01/01/2027 - 01/14/2027 early"
      expect(refusal(rows_csv(rows), ".csv").problems).to eq([
        "Row 5 Time period looks like a formula. Enter a date range like 01/01/2026 - 01/15/2026",
        "Row 6 Time period isn't a date range like 01/01/2026 - 01/15/2026 (paid 01/01/2027 - 01/14/2027 early)"
      ])
    end

    it "refuses a formula Name and a trailing formula past the last value column" do
      rows = quickbooks_rows([ "Example, Ana", "Example, Ben" ])
      error = refusal(rows_xlsx(rows, formulas: { [ 4, 0 ] => "=\"Example, Ana\"", [ 5, 25 ] => "=1+1" }), ".xlsx")
      expect(error.problems).to eq([
        "Row 5 Name has a formula (cell A5). Paste values only and upload again",
        "Row 6 has a formula in cell Z6. Paste values only and upload again"
      ])
    end

    it "reads -0.00 as 0.00, employer tax aliases, and a blank Medicare cell as missing" do
      rows = quickbooks_rows([ "Example, Ana" ], total: nil)
      rows[3] = rows[3].map { |header| header.sub("Employer taxes - SS", "Employer taxes - Social Security Employer").sub("Employer taxes - Med", "Employer taxes - Medicare Employer") }
      rows[3] << "Employee taxes - Additional Medicare"
      rows[3] << "Employer taxes - FUTA"
      rows[4][5] = "-0.00"
      rows[4][8] = nil
      rows[4] << "-"
      rows[4] << "12.00"
      result = parse_register(rows_csv(rows), ".csv")
      amounts = result.periods.first.rows.first.amounts
      expect(amounts).to include("pretax_deductions" => "0.00", "employer_social_security_tax" => "124.00", "employer_medicare_tax" => "29.00")
      expect(amounts["medicare_tax"]).to be_nil
      expect(result.warnings).to include(a_string_including("“Employer taxes - FUTA” isn’t a Guam payroll field"))
    end

    it "refuses a formula cell in a paycheck row of a workbook" do
      error = refusal(quickbooks_xlsx([ "Example, Ana", "Example, Ben" ], formula_cell: 4), ".xlsx")
      expect(error.problems).to eq([ "Row 5 has a formula in cell E5. Paste values only and upload again" ])
    end

    it "preserves zero-padded display digits for numeric check-number cells while keeping stored numeric amounts" do
      rows = quickbooks_rows([ "Example, Ana" ])
      rows[3] = rows[3] + [ "Check Number" ]
      rows[4] = rows[4] + [ 123 ]
      rows[5] = rows[5] + [ nil ]
      package = Axlsx::Package.new
      package.workbook.add_worksheet(name: "Payroll Details") do |sheet|
        zero_pad = package.workbook.styles.add_style(format_code: "00000")
        rows.each_with_index do |row, index|
          values = row.map.with_index do |value, col|
            col < 14 && value.is_a?(String) && value.match?(/\A-?\d+(\.\d+)?\z/) && index > 3 ? BigDecimal(value).to_f : value
          end
          styles = index == 4 ? Array.new(14, nil) + [ zero_pad ] : nil
          sheet.add_row(values, style: styles, escape_formulas: false)
        end
      end
      result = parse_register(package.to_stream.read, ".xlsx")
      row = result.periods.first.rows.first
      expect(row.payment_reference).to eq("00123")
      expect(row.amounts["gross_pay"]).to eq("2000.00")
    end

    it "checks every numeric QuickBooks column individually before combining fields" do
      # Breakdown column mismatch caught even when Gross pay - total ties.
      rows = quickbooks_rows([ "Example, Ana", "Example, Ben" ])
      rows.last[3] = "3999.99"
      error = refusal(rows_csv(rows), ".csv")
      expect(error.problems).to eq([ "Gross pay - Regular: Total row 3999.99, paycheck rows 4000.00 (difference -0.01)" ])

      # Opposite 1-cent errors on Medicare and Additional Medicare never cancel out.
      med_rows = quickbooks_rows([ "Example, Ana", "Example, Ben" ])
      med_rows[3] = med_rows[3] + [ "Employee taxes - Additional Medicare" ]
      med_rows[4] = med_rows[4] + [ "-10.00" ]
      med_rows[5] = med_rows[5] + [ "-10.00" ]
      med_rows[6] = med_rows[6] + [ "-19.99" ]
      med_rows[6][8] = "-58.01"
      med_error = refusal(rows_csv(med_rows), ".csv")
      expect(med_error.problems).to contain_exactly(
        "Employee taxes - Med: Total row 58.01, paycheck rows 58.00 (difference +0.01)",
        "Employee taxes - Additional Medicare: Total row 19.99, paycheck rows 20.00 (difference -0.01)"
      )

      # Formula Total cell on a breakdown column is reported as unchecked.
      formula_rows = quickbooks_rows([ "Example, Ana", "Example, Ben" ])
      tieout = parse_register(rows_xlsx(formula_rows, formulas: { [ formula_rows.size - 1, 3 ] => "=SUM(D5:D6)" }), ".xlsx").tieout
      expect(tieout.unchecked).to include({ "pay_date" => nil, "field" => "Gross pay - Regular", "reason" => "formula" })

      # Tax group summary columns (Employee taxes - total, Employer taxes - total) also tie out individually.
      tax_total_rows = quickbooks_rows([ "Example, Ana", "Example, Ben" ])
      tax_total_rows[3] = tax_total_rows[3] + [ "Employee taxes - total", "Employer taxes - total" ]
      tax_total_rows[4] = tax_total_rows[4] + [ "-353.00", "153.00" ]
      tax_total_rows[5] = tax_total_rows[5] + [ "-353.00", "153.00" ]
      tax_total_rows[6] = tax_total_rows[6] + [ "-705.99", "306.01" ]
      tax_total_error = refusal(rows_csv(tax_total_rows), ".csv")
      expect(tax_total_error.problems).to contain_exactly(
        "Employee taxes - total: Total row 705.99, paycheck rows 706.00 (difference -0.01)",
        "Employer taxes - total: Total row 306.01, paycheck rows 306.00 (difference +0.01)"
      )
    end

    it "does not skip dated employee rows whose name starts with Total" do
      rows = quickbooks_rows([ "Total, Ana", "Example, Ben" ], total: nil)
      result = parse_register(rows_csv(rows), ".csv")
      expect(result.periods.first.rows.map(&:source_name)).to eq([ "Total, Ana", "Example, Ben" ])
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
