# frozen_string_literal: true

require "rails_helper"
require "caxlsx"

RSpec.describe PayrollImport::LoanTipExcelParser do
  def build_workbook(summary: false)
    tempfile = Tempfile.new([ "mosa-loans-tips", ".xlsx" ])
    package = Axlsx::Package.new

    package.workbook.add_worksheet(name: described_class::TIPS_BOH_SHEET) do |sheet|
      add_header_rows(sheet, title: "TIPS - BOH (KITCHEN)")
      sheet.add_row([ 1, nil, "Kitchen", "Employee", "Kitchen", 125.25 ])
      sheet.add_row([ 2, nil, "Dual", "Pool", "Kitchen", 10.00 ])
    end

    package.workbook.add_worksheet(name: described_class::TIPS_FOH_SHEET) do |sheet|
      add_header_rows(sheet, title: "TIPS - FOH (JOINT)")
      sheet.add_row([ 1, nil, "Joint", "Employee", "Joint", 225.75 ])
      sheet.add_row([ 2, nil, "Dual", "Pool", "Joint", 15.00 ])
    end

    package.workbook.add_worksheet(name: described_class::LOANS_SHEET) do |sheet|
      add_header_rows(sheet, title: "LOANS (DO NOT ENTER INSTALLMENT PAYMENTS)")
      sheet.add_row([ 1, nil, "Recurring", "Employee", "Joint", 50.00 ])
      sheet.add_row([ 2, nil, "Mixed", "Loan", "Kitchen", 20.00 ])
    end

    package.workbook.add_worksheet(name: described_class::INSTALLMENT_SHEET) do |sheet|
      add_header_rows(sheet, title: "INSTALLMENT LOANS")
      sheet.add_row([ 1, nil, "Installment", "Employee", "Joint", 300.00, 75.00, 50.00, 325.00 ])
      sheet.add_row([ 2, nil, "Mixed", "Loan", "Kitchen", 100.00, nil, 25.00, 75.00 ])
      sheet.add_row([ 3, nil, "Mixed", "Loan", "Kitchen", 100.00, 10.00, 15.00, 95.00 ])
    end

    package.workbook.add_worksheet(name: "SUMMARY") { |sheet| sheet.add_row([ "Summary" ]) } if summary

    package.serialize(tempfile.path)
    tempfile
  end

  it "reads MoSa's current template dates from C2/C3" do
    tempfile = Tempfile.new([ "mosa-current-template", ".xlsx" ])
    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: described_class::LOANS_SHEET) do |sheet|
      sheet.add_row([ "LOANS (Do NOT Enter Any Amounts with Installment Payments)" ])
      sheet.add_row([ "PAY PERIOD ENDING", nil, Date.new(2026, 10, 31) ])
      sheet.add_row([ "PAY DAY", nil, Date.new(2026, 11, 5) ])
      sheet.add_row([ nil, "Nickname", "Last Name", "First Name", "Dept", "ENTER LOAN AMOUNTS HERE" ])
      sheet.add_row([ 1, nil, "Parker", "Jordan", "Hourly Maintenance", 200.00 ])
    end
    package.serialize(tempfile.path)

    result = described_class.parse_with_metadata(tempfile.path)

    expect(result[:metadata]).to include(period_end: Date.new(2026, 10, 31), pay_date: Date.new(2026, 11, 5))
    expect(result[:rows]).to contain_exactly(include(last_name: "Parker", recurring_loan_deduction: 200.00))
  ensure
    tempfile&.unlink
  end

  def legacy_header_workbook(c2:, c3:, f2: nil, f3: nil, amount: 20.00)
    tempfile = Tempfile.new([ "mosa-template", ".xlsx" ])
    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: described_class::LOANS_SHEET) do |sheet|
      sheet.add_row([ "LOANS" ])
      sheet.add_row([ "PAY PERIOD ENDING", nil, c2, nil, nil, f2 ])
      sheet.add_row([ "PAY DAY", nil, c3, nil, nil, f3 ])
      sheet.add_row([ nil, "Nickname", "Last Name", "First Name", "Dept", "Amount" ])
      sheet.add_row([ 1, nil, "Parker", "Jordan", "Hourly Maintenance", amount ], types: [ nil, nil, nil, nil, nil, (:string if amount.is_a?(String)) ])
    end
    package.serialize(tempfile.path)
    tempfile
  end

  it "reads typed US dates with a time as month/day" do
    tempfile = legacy_header_workbook(c2: "11/01/2026 12:00 AM", c3: "11/05/2026 12:00 AM")

    expect(described_class.parse_with_metadata(tempfile.path)[:metadata])
      .to include(period_end: Date.new(2026, 11, 1), pay_date: Date.new(2026, 11, 5))
  ensure
    tempfile&.unlink
  end

  it "refuses a typed amount whose comma is in the wrong place, and still reads a grouped one" do
    bad = legacy_header_workbook(c2: Date.new(2026, 10, 31), c3: Date.new(2026, 11, 5), amount: "1,00")
    good = legacy_header_workbook(c2: Date.new(2026, 10, 31), c3: Date.new(2026, 11, 5), amount: "$1,000.50")

    expect { described_class.parse(bad.path) }
      .to raise_error(described_class::InvalidWorkbook, /#{Regexp.escape(described_class::LOANS_SHEET)} row 5: \u201C1,00\u201D has a comma in the wrong place/)
    expect(described_class.parse(good.path)).to contain_exactly(include(recurring_loan_deduction: 1000.5))
  ensure
    bad&.unlink
    good&.unlink
  end

  it "uses F2/F3 when C2/C3 hold a month label instead of a date" do
    tempfile = legacy_header_workbook(c2: "May 2026", c3: "May 2026", f2: "5/16/2026", f3: "5/21/2026")

    expect(described_class.parse_with_metadata(tempfile.path)[:metadata])
      .to include(period_end: Date.new(2026, 5, 16), pay_date: Date.new(2026, 5, 21))
  ensure
    tempfile&.unlink
  end

  def add_header_rows(sheet, title:)
    sheet.add_row([ title ])
    sheet.add_row([ "PAY PERIOD ENDING", nil, nil, nil, nil, "5/16/2026" ])
    sheet.add_row([ "PAY DAY", nil, nil, nil, nil, "5/21/2026" ])
    sheet.add_row([ nil, "Nickname", "Last Name", "First Name", "Dept", "Amount", "New Loan", "Payment", "Estimated Ending" ])
  end

  it "preserves BOH and FOH tips while keeping the legacy total_tips field" do
    tempfile = build_workbook

    rows = described_class.parse(tempfile.path)
    employee = rows.find { |row| row[:last_name] == "Kitchen" && row[:first_name] == "Employee" }
    dual_pool = rows.find { |row| row[:last_name] == "Dual" && row[:first_name] == "Pool" }

    expect(employee).to include(
      total_tips: 125.25,
      tips_boh: 125.25,
      tips_foh: 0.0,
      tip_pool: "boh"
    )
    expect(dual_pool).to include(
      total_tips: 25.0,
      tips_boh: 10.0,
      tips_foh: 15.0,
      tip_pool: "mixed"
    )
  ensure
    tempfile&.unlink
  end

  it "preserves recurring and installment loan detail while keeping legacy loan_deduction" do
    tempfile = build_workbook

    rows = described_class.parse(tempfile.path)
    recurring = rows.find { |row| row[:last_name] == "Recurring" && row[:first_name] == "Employee" }
    installment = rows.find { |row| row[:last_name] == "Installment" && row[:first_name] == "Employee" }
    mixed = rows.find { |row| row[:last_name] == "Mixed" && row[:first_name] == "Loan" }

    expect(recurring).to include(
      recurring_loan_deduction: 50.0,
      installment_payment: 0.0,
      installment_row_count: 0,
      loan_deduction: 50.0
    )
    expect(installment).to include(
      recurring_loan_deduction: 0.0,
      installment_beginning_balance: 300.0,
      installment_new_amount: 75.0,
      installment_payment: 50.0,
      installment_estimated_ending_balance: 325.0,
      installment_row_count: 1,
      loan_deduction: 50.0
    )
    expect(mixed).to include(
      recurring_loan_deduction: 20.0,
      installment_beginning_balance: 100.0,
      installment_new_amount: 10.0,
      installment_payment: 40.0,
      installment_estimated_ending_balance: 95.0,
      installment_row_count: 2,
      loan_deduction: 60.0
    )
  ensure
    tempfile&.unlink
  end

  describe "reading a clean copy instead of the upload" do
    # What the parser returned before: Roo opened on the upload itself.
    def direct_parse(path)
      xlsx = Roo::Excelx.new(path)
      described_class.new(path).send(:parse_workbook, xlsx)
    rescue described_class::InvalidWorkbook => error
      error.message
    rescue StandardError
      described_class::UNREADABLE
    ensure
      xlsx&.close
    end

    def parse_outcome(path)
      described_class.parse_with_metadata(path)
    rescue described_class::InvalidWorkbook => error
      error.message
    end

    def parse_bytes(bytes)
      with_workbook_file(bytes) { |path| described_class.parse_with_metadata(path) }
    end

    it "returns the same rows and metadata as before for MoSa's change workbooks, as saved by Axlsx, LibreOffice and Python" do
      tempfile = build_workbook
      workbooks = parity_workbooks.merge("Axlsx tips and loans" => File.binread(tempfile.path))
      workbooks["Axlsx tips and loans, LibreOffice"] = libreoffice_resave(workbooks["Axlsx tips and loans"])
      workbooks["Axlsx tips and loans, Python ZIP64"] = python_rewrite(workbooks["Axlsx tips and loans"], "zip64")
      parsed = 0
      workbooks.compact.each do |label, bytes|
        with_workbook_file(bytes) do |path|
          expected = direct_parse(path)
          parsed += 1 if expected.is_a?(Hash) && expected[:rows].any?
          expect(parse_outcome(path)).to eq(expected), label
        end
      end
      expect(parsed).to be >= 8
    ensure
      tempfile&.unlink
    end

    it "refuses macros and sheets past the row limit before Roo reads them, and leaves nothing behind" do
      tempfile = build_workbook
      bytes = File.binread(tempfile.path)
      expect(Roo::Excelx).not_to receive(:new)
      macro = with_crafted_parts(bytes, [ { name: "xl/vbaProject.bin", content: "synthetic" } ])
      expect { parse_bytes(macro) }.to raise_error(described_class::InvalidWorkbook, /contains macros/)

      rows = (5..20_004).map { |number| %(<row r="#{number}"><c r="F#{number}"><v>1</v></c></row>) }.join
      long = with_crafted_part(bytes, "xl/worksheets/sheet1.xml") { |sheet| sheet.sub("</sheetData>", "#{rows}</sheetData>") }
      expect { Timeout.timeout(10) { parse_bytes(long) } }.to raise_error(described_class::InvalidWorkbook, /TIPS - BOH exceeds the maximum supported 10000 rows/)

      far = with_crafted_part(bytes, "xl/worksheets/sheet1.xml") { |sheet| sheet.sub("</sheetData>", '<row r="9"><c r="ZZZZZZ9"><v>1</v></c></row></sheetData>') }
      expect { parse_bytes(far) }.to raise_error(described_class::InvalidWorkbook, /exceeds the maximum supported 16384 columns/)
    ensure
      tempfile&.close!
    end

    # Round 9 review of #720: the parser never reads SUMMARY, so its rows can't refuse the workbook.
    it "holds only the sheets it reads to the row limit" do
      tempfile = build_workbook(summary: true)
      bytes = File.binread(tempfile.path)
      summary_part = "xl/worksheets/sheet5.xml"
      expect(parts_of(bytes).to_h.fetch(summary_part)).to include("Summary")
      far_row = ->(part) { with_crafted_part(bytes, part) { |sheet| sheet.sub("</sheetData>", '<row r="10001"><c r="A10001"><v>1</v></c></row></sheetData>') } }

      expect(parse_bytes(far_row.call(summary_part))).to eq(described_class.parse_with_metadata(tempfile.path))
      expect { parse_bytes(far_row.call("xl/worksheets/sheet1.xml")) }
        .to raise_error(described_class::InvalidWorkbook, /TIPS - BOH exceeds the maximum supported 10000 rows/)
    ensure
      tempfile&.close!
    end

    # Round 4 review of #723.
    it "reads an empty START HERE sheet as no metadata instead of looping forever" do
      package = Axlsx::Package.new
      package.workbook.add_worksheet(name: "START HERE")
      package.workbook.add_worksheet(name: described_class::TIPS_BOH_SHEET) { |sheet| sheet.add_row([ "x" ]) }
      bytes = package.to_stream.read
      expect { Timeout.timeout(5) { parse_bytes(bytes) } }.to raise_error(described_class::InvalidWorkbook, /change workbook version is not supported/)
    end

    it "refuses a far cell hidden after a nested row before Roo walks the sheet" do
      tempfile = build_workbook
      bytes = File.binread(tempfile.path)
      expect(Roo::Excelx).not_to receive(:new)
      nested = with_crafted_part(bytes, "xl/worksheets/sheet1.xml") do |sheet|
        sheet.sub("</sheetData>", '<row r="9"><c r="A9"><extLst><row/></extLst></c><c r="F99999999"><v>1</v></c></row></sheetData>')
      end
      expect { Timeout.timeout(10) { parse_bytes(nested) } }.to raise_error(described_class::InvalidWorkbook, /TIPS - BOH exceeds the maximum supported 10000 rows/)
    ensure
      tempfile&.close!
    end

    # Round 5 review of #720 and #723: Roo reads x:r as r once it drops prefixes.
    it "refuses a prefixed cell reference or a folder holding bytes before Roo walks the sheet, so neither can hang it" do
      tempfile = build_workbook
      bytes = File.binread(tempfile.path)
      expect(Roo::Excelx).not_to receive(:new)
      [ '<c x:r="F99999999"><v>1</v></c>', '<c x:r="F99999999" r="F9"><v>1</v></c>' ].each do |cells|
        far = with_crafted_part(bytes, "xl/worksheets/sheet1.xml") do |sheet|
          sheet.sub("<worksheet ", '<worksheet xmlns:x="urn:x" ').sub("</sheetData>", %(<row r="9">#{cells}</row></sheetData>))
        end
        expect { Timeout.timeout(10) { parse_bytes(far) } }.to raise_error(described_class::InvalidWorkbook, described_class::UNREADABLE), cells
      end
      hidden = with_crafted_parts(bytes, [ { name: "hidden/", content: "\0" * (30 << 20) } ])
      expect { parse_bytes(hidden) }.to raise_error(described_class::InvalidWorkbook, described_class::UNREADABLE)
    ensure
      tempfile&.unlink
    end

    it "reads a SheetJS export, whose content types declare a macro type for an extension no part has" do
      parsed = parse_bytes(sheetjs_export_bytes)
      expect(parsed[:rows].map { |row| row.values_at(:last_name, :first_name, :tips_boh) }).to eq([ [ "Sample", "Avery", 125.5 ], [ "Example", "Blake", 80.0 ] ])
      expect(parsed[:metadata]).to include(schema_version: "mosa-legacy-workbook")
    end

    it "reads a workbook whose numbered parts and hyperlinks once reached Roo, within a deadline" do
      tempfile = build_workbook
      bytes = File.binread(tempfile.path)
      numbered = with_crafted_parts(bytes, [
        { name: "xl/comments1000000000.xml", content: %(<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"/>) },
        { name: "xl/worksheets/_rels/sheet1000000000.xml.rels", content: %(<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>) }
      ])
      expect(Timeout.timeout(10) { parse_bytes(numbered) }).to eq(described_class.parse_with_metadata(tempfile.path))
    ensure
      tempfile&.unlink
    end
  end
end
