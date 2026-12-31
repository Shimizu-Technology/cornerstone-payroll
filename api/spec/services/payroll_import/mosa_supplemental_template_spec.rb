# frozen_string_literal: true

require "rails_helper"
require "caxlsx"

RSpec.describe PayrollImport::MosaSupplementalTemplate do
  let(:company) { create(:company, name: "MoSa Test", payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:pay_period) do
    create(
      :pay_period,
      company: company,
      start_date: Date.new(2026, 9, 13),
      end_date: Date.new(2026, 9, 26),
      pay_date: Date.new(2026, 10, 2)
    )
  end

  def workbook_from(bytes)
    file = Tempfile.new([ "mosa-change-template", ".xlsx" ])
    file.binmode
    file.write(bytes)
    file.close
    [ Roo::Spreadsheet.open(file.path), file ]
  end

  it "generates a period-bound workbook prefilled with stable employee IDs" do
    employee = create(
      :employee,
      company: company,
      first_name: "Avery",
      last_name: "Example",
      employment_type: "salary",
      salary_type: "variable",
      pay_rate: 0
    )
    generator = described_class.new(pay_period)
    workbook, file = workbook_from(generator.generate)

    expect(workbook.sheets).to contain_exactly(
      "START HERE",
      described_class::EMPLOYEE_CHANGES_SHEET,
      described_class::OWNER_PERIOD_PAY_SHEET,
      described_class::ONE_TIME_COMPONENTS_SHEET,
      described_class::DEDUCTIONS_LOANS_SHEET
    )
    start = workbook.sheet("START HERE")
    metadata = (1..start.last_row).to_h { |row| [ start.cell(row, 1), start.cell(row, 2) ] }
    expect(metadata).to include(
      "Schema version" => described_class::SCHEMA_VERSION,
      "Company ID" => company.id,
      "Pay period start" => pay_period.start_date,
      "Pay period end" => pay_period.end_date,
      "Pay date" => pay_period.pay_date
    )
    changes = workbook.sheet(described_class::EMPLOYEE_CHANGES_SHEET)
    expect(changes.row(2).first(3)).to eq([ employee.id, employee.full_name, employee.department.name ])
    owner_pay = workbook.sheet(described_class::OWNER_PERIOD_PAY_SHEET)
    expect(owner_pay.row(2).first(5)).to eq([ employee.id, employee.full_name, nil, "THIS EMPLOYEE ONLY", pay_period.pay_date ])
    components = workbook.sheet(described_class::ONE_TIME_COMPONENTS_SHEET)
    expect(components.row(2).first(2)).to eq([ employee.id, employee.full_name ])
    expect(components.row(3).first(2)).to eq([ employee.id, employee.full_name ])
    expect(generator.filename).to eq("mosa-test-payroll-changes-2026-09-26.xlsx")
  ensure
    file&.unlink
  end

  it "prefills active recurring components as reviewable reference rows" do
    employee = create(:employee, company: company, first_name: "Sarah", last_name: "Owner")
    definition = create(
      :payroll_field_definition,
      company: company,
      name: "401k employee",
      kind: "deduction",
      tax_treatment: "pre_tax_deduction",
      category: "retirement",
      amount_type: "fixed"
    )
    EmployeePayrollField.create!(employee: employee, payroll_field_definition: definition, amount: 125)

    workbook, file = workbook_from(described_class.new(pay_period).generate)
    row = workbook.sheet(described_class::DEDUCTIONS_LOANS_SHEET).row(2)

    expect(row.first(9)).to eq([
      employee.id, employee.full_name, definition.id, definition.name, "retirement", 125,
      "KEEP", nil, pay_period.pay_date
    ])
  ensure
    file&.unlink
  end
end

RSpec.describe PayrollImport::LoanTipExcelParser, "generated MoSa template" do
  def generated_workbook(employee_id:, employee_name:, period_start: Date.new(2026, 9, 13), period_end: Date.new(2026, 9, 26), pay_date: Date.new(2026, 10, 2), no_changes: "NO", owner_scope: "THIS EMPLOYEE ONLY", include_other_changes: true, schema_version: PayrollImport::MosaSupplementalTemplate::SCHEMA_VERSION, owner_period_pay: BigDecimal("9000.00"), tips_boh: nil, tips_foh: nil, recurring_loan_amount: nil, reimbursement: 150)
    file = Tempfile.new([ "generated-mosa-changes", ".xlsx" ])
    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: "START HERE") do |sheet|
      [
        [ "Schema version", schema_version ],
        [ "Company ID", 44 ],
        [ "Pay period start", period_start ],
        [ "Pay period end", period_end ],
        [ "Pay date", pay_date ],
        [ "Template revision", 2 ],
        [ "Prior revision replaced", 1 ],
        [ "Submitter", "Payroll contact" ],
        [ "Submitted at", "2026-09-27T09:00:00+10:00" ],
        [ "Revel filename", "payroll_2026-09-13_to_2026-09-26.pdf" ],
        [ "No supplemental changes? (YES/NO)", no_changes ],
        [ "Attestation", "Confirmed" ]
      ].each { |row| sheet.add_row(row) }
    end
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::EMPLOYEE_CHANGES_SHEET) do |sheet|
      sheet.add_row(Array.new(8) { |index| "Header #{index}" })
      if include_other_changes || !tips_boh.nil? || !tips_foh.nil?
        sheet.add_row([ employee_id, employee_name, "FOH", tips_boh || 10, tips_foh || 25, "YES", "Email approval", "Test change" ])
      end
    end
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::OWNER_PERIOD_PAY_SHEET) do |sheet|
      sheet.add_row(Array.new(7) { |index| "Header #{index}" })
      sheet.add_row([ employee_id, employee_name, owner_period_pay, owner_scope, pay_date, "Owner instruction", "Separate amount" ]) unless owner_period_pay.nil?
    end
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::ONE_TIME_COMPONENTS_SHEET) do |sheet|
      sheet.add_row(Array.new(10) { |index| "Header #{index}" })
      if include_other_changes
        sheet.add_row([ employee_id, employee_name, "REIMBURSEMENT", "Travel reimbursement", reimbursement, "reimbursement", nil, pay_date, "Approved receipt", "September travel" ])
        sheet.add_row([ employee_id, employee_name, "POST-TAX DEDUCTION", "Uniform repayment", 20, "other", "MoSa", pay_date, "Signed instruction", nil ])
      end
    end
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::DEDUCTIONS_LOANS_SHEET) do |sheet|
      sheet.add_row(Array.new(17) { |index| "Header #{index}" })
      if include_other_changes || !recurring_loan_amount.nil?
        amount = recurring_loan_amount || 5
        opening = include_other_changes ? 300 : 0
        payment = include_other_changes ? 50 : 0
        ending = include_other_changes ? 250 : 0
        sheet.add_row([ employee_id, employee_name, 9, "Owner loan", "loan", 50, "KEEP", amount, Date.new(2026, 9, 13), nil, opening, 0, payment, ending, "MoSa", "Signed schedule", nil ])
      end
    end
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::HOUR_CORRECTIONS_SHEET) do |sheet|
      sheet.add_row(Array.new(10) { |index| "Header #{index}" })
    end
    package.serialize(file.path)
    file
  end

  [ nil, "cornerstone-mosa-supplemental/typo" ].each do |schema_version|
    label = schema_version.nil? ? "blank" : "misspelled"

    it "rejects a #{label} schema when START HERE is present" do
      file = generated_workbook(employee_id: 44, employee_name: "Avery Example", schema_version: schema_version)

      expect { described_class.parse(file.path) }.to raise_error(ArgumentError, /version is not supported/)
    ensure
      file&.unlink
    end
  end

  it "treats negative tips and loan amounts as changes when no changes is attested" do
    negative_tips = generated_workbook(
      employee_id: 44,
      employee_name: "Avery Example",
      no_changes: "YES",
      include_other_changes: false,
      owner_period_pay: nil,
      tips_boh: BigDecimal("-1.00"),
      tips_foh: BigDecimal("0.00")
    )
    negative_loan = generated_workbook(
      employee_id: 44,
      employee_name: "Avery Example",
      no_changes: "YES",
      include_other_changes: false,
      owner_period_pay: nil,
      recurring_loan_amount: BigDecimal("-1.00")
    )

    expect { described_class.parse(negative_tips.path) }.to raise_error(ArgumentError, /says there are no supplemental changes/)
    expect { described_class.parse(negative_loan.path) }.to raise_error(ArgumentError, /says there are no supplemental changes/)
  ensure
    negative_tips&.unlink
    negative_loan&.unlink
  end

  it "accepts zero values when no changes is attested" do
    file = generated_workbook(
      employee_id: 44,
      employee_name: "Avery Example",
      no_changes: "YES",
      include_other_changes: false,
      owner_period_pay: nil,
      tips_boh: BigDecimal("0.00"),
      tips_foh: BigDecimal("0.00"),
      recurring_loan_amount: BigDecimal("0.00")
    )

    expect(described_class.parse(file.path)).to contain_exactly(include(total_tips: BigDecimal("0.00")))
  ensure
    file&.unlink
  end

  # "1,00" used to lose its comma and pay 100.00.
  it "refuses a comma in the wrong place in a one-time line, owner pay or tips, naming the row" do
    {
      { reimbursement: "1,00" } => /ONE-TIME COMPONENTS row 2: Amount: \u201C1,00\u201D has a comma in the wrong place/,
      { owner_period_pay: "9,00.00" } => /OWNER PERIOD PAY row 2: Pay this employee: \u201C9,00\.00\u201D has a comma/,
      { reimbursement: "1,00." } => /ONE-TIME COMPONENTS row 2: Amount: \u201C1,00\.\u201D has a comma/,
      { reimbursement: "0,500" } => /ONE-TIME COMPONENTS row 2: Amount: \u201C0,500\u201D has a comma/,
      { tips_boh: "1,00." } => /EMPLOYEE CHANGES row 2: \u201C1,00\.\u201D has a comma/,
      { tips_boh: "1,2" } => /EMPLOYEE CHANGES row 2: \u201C1,2\u201D has a comma/
    }.each do |cells, message|
      file = generated_workbook(employee_id: 44, employee_name: "Avery Example", **cells)
      expect { described_class.parse(file.path) }.to raise_error(described_class::InvalidWorkbook, message)
    ensure
      file&.unlink
    end
  end

  it "still reads amounts typed with ordinary thousands commas" do
    file = generated_workbook(employee_id: 44, employee_name: "Avery Example", reimbursement: "1,250.00", owner_period_pay: "$9,000.00")
    row = described_class.parse(file.path).first

    expect(row[:period_pay]).to eq(9_000)
    expect(row[:payroll_components].map { |line| line[:amount] }).to include(1_250)
  ensure
    file&.unlink
  end

  it "rejects a combined owner amount" do
    file = generated_workbook(employee_id: 44, employee_name: "Avery Example", owner_scope: "BOTH OWNERS")

    expect { described_class.parse(file.path) }.to raise_error(ArgumentError, /Combined owner amounts are not accepted/)
  ensure
    file&.unlink
  end

  it "parses supported changes by stable employee ID and reconciles loan balances" do
    file = generated_workbook(employee_id: 44, employee_name: "Avery Example")
    parsed = described_class.parse_with_metadata(file.path)

    expect(parsed[:metadata]).to include(
      schema_version: PayrollImport::MosaSupplementalTemplate::SCHEMA_VERSION,
      company_id: 44,
      period_start: Date.new(2026, 9, 13),
      period_end: Date.new(2026, 9, 26),
      pay_date: Date.new(2026, 10, 2),
      prior_revision_replaced: "1",
      submitter: "Payroll contact",
      attestation: "Confirmed"
    )
    expect(parsed[:rows]).to contain_exactly(include(
      employee_id: 44,
      employee_name: "Avery Example",
      total_tips: 35.0,
      tips_boh: 10.0,
      tips_foh: 25.0,
      tips_already_paid: true,
      period_pay: 9_000.0,
      period_pay_evidence: include(scope: "THIS EMPLOYEE ONLY", source: "Owner instruction"),
      payroll_components: contain_exactly(
        include(label: "Travel reimbursement", amount: 150.0, tax_treatment: "non_taxable_addition"),
        include(label: "Uniform repayment", amount: 20.0, tax_treatment: "post_tax_deduction", payee_name: "MoSa")
      ),
      one_payroll_deduction: 0.0,
      recurring_loan_deduction: 5.0,
      installment_beginning_balance: 300.0,
      installment_new_amount: 0.0,
      installment_payment: 50.0,
      installment_estimated_ending_balance: 250.0,
      loan_deduction: 55.0
    ))
  ensure
    file&.unlink
  end

  it "rejects recurring setup changes and new loan advances instead of silently treating them as one-payroll deductions" do
    file = generated_workbook(employee_id: 44, employee_name: "Avery Example")
    sheet = Roo::Spreadsheet.open(file.path).sheet(PayrollImport::MosaSupplementalTemplate::DEDUCTIONS_LOANS_SHEET)
    expect(sheet.cell(2, 7)).to eq("KEEP")

    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: "START HERE") do |start|
      start.add_row([ "Schema version", PayrollImport::MosaSupplementalTemplate::SCHEMA_VERSION ])
    end
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::EMPLOYEE_CHANGES_SHEET) { |changes| changes.add_row(Array.new(12)) }
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::DEDUCTIONS_LOANS_SHEET) do |loans|
      loans.add_row(Array.new(17))
      loans.add_row([ 44, "Avery Example", 9, "Owner loan", "loan", 50, "CHANGE", 75, nil, nil, 300, 25, 75, 250 ])
    end
    package.serialize(file.path)

    expect { described_class.parse(file.path) }.to raise_error(ArgumentError, /must be made and reviewed in Cornerstone/)
  ensure
    file&.unlink
  end

  it "rejects owner pay when the sender attests that there are no supplemental changes" do
    file = generated_workbook(employee_id: 44, employee_name: "Avery Example", no_changes: "YES", include_other_changes: false)

    expect { described_class.parse(file.path) }.to raise_error(ArgumentError, /says there are no supplemental changes/)
  ensure
    file&.unlink
  end

  it "rejects populated hour corrections from an earlier workbook version" do
    file = generated_workbook(employee_id: 44, employee_name: "Avery Example")
    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: "START HERE") do |start|
      start.add_row([ "Schema version", PayrollImport::MosaSupplementalTemplate::SCHEMA_VERSION ])
    end
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::EMPLOYEE_CHANGES_SHEET) { |changes| changes.add_row(Array.new(12)) }
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::DEDUCTIONS_LOANS_SHEET) { |loans| loans.add_row(Array.new(17)) }
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::HOUR_CORRECTIONS_SHEET) do |hours|
      hours.add_row(Array.new(10))
      hours.add_row([ 44, "Avery Example", Date.new(2026, 9, 14), "regular", "ADD", 2, "Missed punch" ])
    end
    package.serialize(file.path)

    expect { described_class.parse(file.path) }.to raise_error(ArgumentError, /cannot silently change Revel hours/)
  ensure
    file&.unlink
  end

  it "rejects an ending balance that does not reconcile" do
    file = Tempfile.new([ "bad-generated-mosa-changes", ".xlsx" ])
    file_path = file.path
    file.close
    # Build the same source with an intentionally wrong ending balance.
    package = Axlsx::Package.new
    package.workbook.add_worksheet(name: "START HERE") do |sheet|
      sheet.add_row([ "Schema version", PayrollImport::MosaSupplementalTemplate::SCHEMA_VERSION ])
    end
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::EMPLOYEE_CHANGES_SHEET) { |sheet| sheet.add_row(Array.new(12)) }
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::DEDUCTIONS_LOANS_SHEET) do |sheet|
      sheet.add_row(Array.new(17))
      sheet.add_row([ 44, "Avery Example", 9, "Owner loan", "loan", 50, "CHANGE", nil, nil, nil, 300, 25, 50, 999 ])
    end
    package.workbook.add_worksheet(name: PayrollImport::MosaSupplementalTemplate::HOUR_CORRECTIONS_SHEET) { |sheet| sheet.add_row(Array.new(10)) }
    package.serialize(file_path)

    expect { described_class.parse(file_path) }.to raise_error(ArgumentError, /must equal ending balance/)
  ensure
    file&.unlink
  end
end

# Fills in a downloaded template the way a person would, leaving every other
# cell as it was generated.
RSpec.describe PayrollImport::MosaSupplementalTemplate, "filled in and sent back" do
  # Downloaded before START HERE put the instructions first.
  let(:earlier_template) { Rails.root.join("spec/fixtures/files/mosa_supplemental_template_metadata_first.xlsx") }
  let(:company) { create(:company, name: "Harbor Example Cafe", payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:pay_period) { create(:pay_period, company: company, start_date: Date.new(2026, 9, 13), end_date: Date.new(2026, 9, 26), pay_date: Date.new(2026, 10, 2)) }
  let!(:employee) { create(:employee, company: company, id: 990_101, first_name: "Avery", last_name: "Example") }
  let!(:loan) do
    EmployeeLoan.create!(company: company, employee: employee, name: "Tool loan", original_amount: 300, current_balance: 300, payment_amount: 50,
      deduction_type: DeductionType.create!(company: company, name: "Employee loan", category: "post_tax", sub_category: "loan"))
  end
  let(:filled) do
    {
      described_class::EMPLOYEE_CHANGES_SHEET => { "D2" => 10, "E2" => 25.5, "F2" => "YES" },
      described_class::ONE_TIME_COMPONENTS_SHEET => { "C2" => "BONUS", "D2" => "Thank you bonus", "E2" => 100, "F2" => "other", "I2" => "Approved by email" },
      described_class::DEDUCTIONS_LOANS_SHEET => { "H2" => 50 }
    }
  end

  def fill(source, sheets)
    names = Roo::Excelx.new(source).sheets
    file = Tempfile.new([ "filled-template", ".xlsx" ])
    Zip::OutputStream.open(file.path) do |out|
      Zip::File.open(source).each do |entry|
        body = entry.get_input_stream.read
        cells = entry.name =~ %r{worksheets/sheet(\d+)\.xml} && sheets[names[Regexp.last_match(1).to_i - 1]]
        out.put_next_entry(entry.name)
        out.write(cells ? fill_sheet(body, cells) : body)
      end
    end
    file
  end

  def fill_sheet(xml, cells)
    document = Nokogiri::XML(xml)
    cells.each do |address, value|
      cell = document.at_xpath("//*[local-name()='c'][@r='#{address}']") || raise("no cell #{address}")
      cell.children.remove
      cell["t"] = value.is_a?(String) ? "inlineStr" : "n"
      cell.inner_html = value.is_a?(String) ? "<is><t>#{value}</t></is>" : "<v>#{value}</v>"
    end
    document.to_xml
  end

  def generated
    file = Tempfile.new([ "template", ".xlsx" ])
    file.binmode
    file.write(described_class.new(pay_period).generate)
    file.close
    file
  end

  def parse(file) = PayrollImport::LoanTipExcelParser.parse_with_metadata(file.path)

  def start_rows(path) = Roo::Excelx.new(path).sheet("START HERE").to_a

  it "tells people what to do first and keeps Cornerstone's own facts at the bottom" do
    rows = start_rows(generated.path)
    text = rows.flatten.compact.join("\n")

    expect(rows.first.first).to eq("Harbor Example Cafe: tips and loans for payroll Sep 13–26, 2026")
    expect(rows.index { |row| row.first == "What to do" }).to be < rows.index { |row| row.first == "Cornerstone use only. Please don't change these." }
    below = rows.drop(rows.index { |row| row.first == "Cornerstone use only. Please don't change these." })
    expect(below.map(&:first)).to include("Schema version", "Company ID", "Pay period start", "Submitter", "Attestation")
    expect(text).to include("If someone isn't in the Revel report, or took vacation or other paid time off, type their hours on the page where you send this file.")
    expect(text).not_to match(/schema version.*What to do/mi)
    expect(Roo::Excelx.new(generated.path).sheets.grep(/hour/i)).to be_empty
  end

  it "reads a filled-in template and one downloaded before the new layout the same way" do
    expect(start_rows(earlier_template.to_s)[3].first).to eq("Schema version")
    now = parse(fill(generated.path, filled))
    before = parse(fill(earlier_template.to_s, filled))

    expect(now[:rows]).to contain_exactly(include(employee_id: 990_101, total_tips: 35.5, tips_boh: 10, tips_foh: 25.5, tips_already_paid: true,
      loan_deduction: 50, payroll_components: contain_exactly(include(label: "Thank you bonus", amount: 100))))
    # Only the loan's own record number differs between the two files.
    expect(before[:rows].map { |row| row.except(:component_reference) }).to eq(now[:rows].map { |row| row.except(:component_reference) })
    expect(now[:metadata]).to include(schema_version: described_class::SCHEMA_VERSION, company_id: company.id, period_start: Date.new(2026, 9, 13),
      period_end: Date.new(2026, 9, 26), pay_date: Date.new(2026, 10, 2), template_revision: 1, no_changes: false,
      attestation: "I confirm these payroll changes are complete and accurate.")
    expect(before[:metadata].except(:company_id)).to eq(now[:metadata].except(:company_id))
  end

  it "honors YES for nothing to report in either layout" do
    {
      generated.path => described_class::NOTHING_TO_REPORT_LABEL,
      earlier_template.to_s => described_class::EARLIER_NOTHING_TO_REPORT_LABEL
    }.each do |path, label|
      answer = { "START HERE" => { "B#{start_rows(path).index { |row| row.first == label } + 1}" => "YES" } }
      expect(parse(fill(path, answer))).to include(rows: [], metadata: include(no_changes: true))
      expect { parse(fill(path, filled.merge(answer))) }.to raise_error(ArgumentError, /says there are no supplemental changes/)
    end
  end
end
