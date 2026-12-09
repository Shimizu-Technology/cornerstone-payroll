# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Scheduled loan pay stubs and check stubs" do
  let(:company) { create(:company, name: "Synthetic Demo Co") }
  let(:actor) { create(:user, company: company, name: "Synthetic Admin") }
  let(:employee) { create(:employee, company: company, first_name: "Morgan", last_name: "Lee", pay_rate: 30) }
  let(:period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31),
      pay_date: Date.new(2026, 12, 31), committed_at: Time.zone.local(2026, 12, 31, 9))
  end
  let(:item) do
    create(:payroll_item, company: company, employee: employee, pay_period: period,
      hours_worked: 80, pay_rate: 30, gross_pay: 2400, net_pay: 1800,
      withholding_tax: 200, social_security_tax: 148.80, medicare_tax: 34.80,
      total_deductions: 150, payment_delivery_method: "paper_check", check_number: "1001")
  end
  let(:activation) { schedule_activation!(company, actor) }

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join("\n")
  end

  it "renders notes under itemized deductions, path-2 field entries, and keeps fingerprints unchanged when there are no notes" do
    # Path 1 / itemized deduction
    truck_type = DeductionType.create!(company: company, name: "Truck loan", category: "post_tax", sub_category: "loan", active: true)
    truck_loan = scheduled_loan!(employee, actor: actor, name: "Truck loan", deduction_type: truck_type, payment_amount: 100)
    item.payroll_item_deductions.create!(deduction_type: truck_type, employee_loan: truck_loan, category: "post_tax", label: "Truck loan", amount: 150)

    # Path 2 / payroll field entry (with mirrored deduction row skipped by QuickbooksPayrollReportData)
    tool_field_def = create(:payroll_field_definition, company: company, name: "Tool Loan", kind: "deduction",
      category: "loan", tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 50)
    tool_type = DeductionType.create!(company: company, name: "Tool Loan", category: "post_tax", sub_category: "loan", active: true)
    tool_loan = scheduled_loan!(employee, actor: actor, name: "Tool Loan", payment_amount: 50)
    item.payroll_item_field_entries.create!(
      payroll_field_definition: tool_field_def, label: "Tool Loan", kind: "deduction",
      tax_treatment: "post_tax_deduction", category: "loan", amount: 30, source: "employee_default",
      active: true, metadata: { "employee_loan_id" => tool_loan.id }
    )
    item.payroll_item_deductions.create!(deduction_type: tool_type, employee_loan: tool_loan, category: "post_tax", label: "Tool Loan", amount: 30)

    baseline_generator = PayStubGenerator.new(PayrollItem.find(item.id))
    baseline_fingerprint = baseline_generator.employee_payroll_facts_sha256
    expect(baseline_generator.statement).not_to have_key(:loan_notes)

    # Plain full payment produces no notes -> fingerprint stays identical to baseline
    plain_line = frozen_schedule_line!(item: item, loan: truck_loan, activation: activation,
      scheduled_amount: 150, carried_in: 0, target: 150, taken: 150)
    plain_generator = PayStubGenerator.new(PayrollItem.find(item.id))
    expect(plain_generator.statement[:loan_notes]).to eq([])
    expect(plain_generator.employee_payroll_facts_sha256).to eq(baseline_fingerprint)
    destroy_frozen_schedule_line!(plain_line)

    # Now add carry note on path 1 and balance-capped final payment on path 2
    frozen_schedule_line!(item: item, loan: truck_loan, activation: activation,
      scheduled_amount: 100, carried_in: 50, target: 150, taken: 150,
      carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ])
    frozen_schedule_line!(item: item, loan: tool_loan, activation: activation,
      scheduled_amount: 30, carried_in: 0, target: 30, taken: 30, balance_capped: true)

    reloaded = PayrollItem.find(item.id)
    generator = PayStubGenerator.new(reloaded)
    expect(generator.employee_payroll_facts_sha256).not_to eq(baseline_fingerprint)

    expect(generator.statement[:loan_notes]).to contain_exactly(
      include(
        employee_loan_id: truck_loan.id,
        loan_name: "Truck loan",
        deduction_label: "Truck loan",
        kind: "deduction",
        lines: [ "Includes $50.00 carried from Nov 25, 2026" ]
      ),
      include(
        employee_loan_id: tool_loan.id,
        loan_name: "Tool Loan",
        deduction_label: "Tool Loan",
        kind: "deduction",
        lines: [ "Final payment; loan paid off" ]
      )
    )

    text = pdf_text(generator.generate)
    expect(text).to include("Includes $50.00 carried from Nov 25, 2026")
    expect(text).to include("Final payment; loan paid off")

    # Turning the switch off does not change reprints (gated on frozen lines, not switch)
    activation.update!(turned_off_at: Time.current, turned_off_by: actor, off_reason: "Reprint test")
    expect(ModuleSwitch.on?(company, LoanSchedules::SCHEDULE_KEY)).to be(false)
    reprint_text = pdf_text(PayStubGenerator.new(PayrollItem.find(item.id)).generate)
    expect(reprint_text).to include("Includes $50.00 carried from Nov 25, 2026")
    expect(reprint_text).to include("Final payment; loan paid off")
  end

  it "prefixes each note with the loan name when two loans share one deduction label" do
    type_a = DeductionType.create!(company: company, name: "Employee Loan A", category: "post_tax", sub_category: "loan", active: true)
    type_b = DeductionType.create!(company: company, name: "Employee Loan B", category: "post_tax", sub_category: "loan", active: true)
    loan_a = scheduled_loan!(employee, actor: actor, name: "Truck loan", deduction_type: type_a, payment_amount: 100)
    loan_b = scheduled_loan!(employee, actor: actor, name: "Gear loan", deduction_type: type_b, payment_amount: 50)
    item.payroll_item_deductions.create!(deduction_type: type_a, employee_loan: loan_a, category: "post_tax", label: "Employee Loan", amount: 150)
    item.payroll_item_deductions.create!(deduction_type: type_b, employee_loan: loan_b, category: "post_tax", label: "Employee Loan", amount: 30)

    frozen_schedule_line!(item: item, loan: loan_a, activation: activation,
      scheduled_amount: 100, carried_in: 50, target: 150, taken: 150,
      carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ])
    frozen_schedule_line!(item: item, loan: loan_b, activation: activation,
      scheduled_amount: 50, carried_in: 0, target: 50, taken: 30)

    notes = PayStubGenerator.new(PayrollItem.find(item.id)).statement[:loan_notes]
    expect(notes.flat_map { |entry| entry[:lines] }).to eq([
      "Truck loan: Includes $50.00 carried from Nov 25, 2026",
      "Gear loan: $30.00 of $50.00 taken; $20.00 carries to your next scheduled payday"
    ])
  end

  it "renders a skipped scheduled loan as a statement note in PayStubGenerator and PayrollPreviewPdf" do
    loan = scheduled_loan!(employee, actor: actor, name: "Truck loan", payment_amount: 100)
    frozen_schedule_line!(item: item, loan: loan, activation: activation,
      scheduled_amount: 100, carried_in: 0, target: 100, taken: 0)

    generator = PayStubGenerator.new(PayrollItem.find(item.id))
    expect(generator.statement[:loan_notes]).to eq([
      {
        employee_loan_id: loan.id,
        loan_name: "Truck loan",
        deduction_label: nil,
        kind: "statement",
        lines: [ "Truck loan: $100.00 scheduled for this payday was not taken and carries to your next scheduled payday." ]
      }
    ])

    stub_pdf = pdf_text(generator.generate)
    expect(stub_pdf).to include("Truck loan: $100.00 scheduled for this payday was not taken and carries to your next scheduled payday.")

    preview_pdf = pdf_text(PayrollPreviewPdf.generate(pay_period: period, company: company, part: "all_stubs"))
    expect(preview_pdf).to include("Truck loan: $100.00 scheduled for this payday was not taken and carries to your next scheduled payday.")
  end

  it "prints compact loan notes on paper check stubs when they fit, and falls back to base rows without refusing when they exceed max_height" do
    truck_type = DeductionType.create!(company: company, name: "Truck loan", category: "post_tax", sub_category: "loan", active: true)
    truck_loan = scheduled_loan!(employee, actor: actor, name: "Truck loan", deduction_type: truck_type, payment_amount: 100)
    item.payroll_item_deductions.create!(deduction_type: truck_type, employee_loan: truck_loan, category: "post_tax", label: "Truck loan", amount: 150)
    frozen_schedule_line!(item: item, loan: truck_loan, activation: activation,
      scheduled_amount: 100, carried_in: 50, target: 150, taken: 150,
      carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ])

    # Fits cleanly on normal stub
    check_text = pdf_text(CheckGenerator.new(PayrollItem.find(item.id), company: company).generate)
    expect(check_text).to include("incl. $50.00 carried")

    # Add extra deductions so adding the note row pushes past max_height, while base rows still fit
    4.times do |idx|
      dtype = DeductionType.create!(company: company, name: "Other Deduction #{idx + 1}", category: "post_tax", sub_category: "other", active: true)
      item.payroll_item_deductions.create!(deduction_type: dtype, category: "post_tax", label: dtype.name, amount: 10)
    end
    # Make a second scheduled loan with 2 note lines to guarantee overflow of the compact stub height
    extra_type = DeductionType.create!(company: company, name: "Gear loan", category: "post_tax", sub_category: "loan", active: true)
    extra_loan = scheduled_loan!(employee, actor: actor, name: "Gear loan", deduction_type: extra_type, payment_amount: 100)
    item.payroll_item_deductions.create!(deduction_type: extra_type, employee_loan: extra_loan, category: "post_tax", label: "Gear loan", amount: 90)
    frozen_schedule_line!(item: item, loan: extra_loan, activation: activation,
      scheduled_amount: 100, carried_in: 50, target: 150, taken: 90,
      carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ])

    # Must NOT raise ReportValidationError; falls back to base rows without notes
    fallback_pdf = nil
    expect { fallback_pdf = CheckGenerator.new(PayrollItem.find(item.id), company: company).generate }.not_to raise_error
    fallback_text = pdf_text(fallback_pdf)
    expect(fallback_text).to include("Truck loan")
    expect(fallback_text).to include("Gear loan")
    expect(fallback_text).not_to include("incl. $50.00 carried")
    expect(fallback_text).not_to include("short, carries")
  end

  it "reads real PR 2 calculated and committed loan_schedule_lines for skipped, carried, short, and path-2 payoff stubs" do
    ensure_verified_test_tax_years(2026)
    co, admin = loan_schedule_company!
    turn_on_loan_schedules!(co, admin)
    emp = sample_employee!(co, "Jordan", pay_rate: 25)
    truck = legacy_scheduled_loan!(emp, actor: admin, name: "Truck loan", amount: 100, balance: 1_000)

    # Path 2: payroll-field scheduled loan with $30 left on a $50 installment (balance-capped payoff)
    field_def = create(:payroll_field_definition, company: co, name: "Tool Loan", kind: "deduction",
      category: "loan", tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 50)
    tool = EmployeeLoan.create!(
      employee: emp, company: co, name: "Tool Loan", payment_amount: 50,
      original_amount: 30, opening_balance: 30, current_balance: 30, balance_as_of: Date.new(2026, 1, 1),
      first_deduction_date: Date.new(2026, 11, 1), status: "active", created_by: admin,
      deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH
    )
    EmployeePayrollField.create!(employee: emp, payroll_field_definition: field_def, employee_loan: tool, amount: 50, active: true)

    # Oct 15 (first payday -> not_scheduled, no notes) and Oct 31 (skip Truck loan -> skipped statement note)
    oct15 = commit_run!(calculate_run!(regular_run!(co, "2026-10-01", "2026-10-15", "2026-10-15"), [ emp ]), admin)
    expect(PayStubGenerator.new(oct15.payroll_items.first).statement[:loan_notes]).to eq([])

    oct31 = commit_run!(calculate_run!(regular_run!(co, "2026-10-16", "2026-10-31", "2026-10-31"), [ emp ],
      named: { emp => { truck => 0 } }), admin)
    oct31_item = oct31.payroll_items.first
    expect(PayStubGenerator.new(oct31_item).statement[:loan_notes]).to contain_exactly(
      include(
        employee_loan_id: truck.id,
        kind: "statement",
        lines: [ "Truck loan: $100.00 scheduled for this payday was not taken and carries to your next scheduled payday." ]
      )
    )

    # Nov 15 (first payday) then Nov 30 (Truck carries $100 from Oct 31 -> target $200, lowered to $140 -> short $60; Tool pays off $30)
    commit_run!(calculate_run!(regular_run!(co, "2026-11-01", "2026-11-15", "2026-11-15"), [ emp ]), admin)
    nov30 = commit_run!(calculate_run!(regular_run!(co, "2026-11-16", "2026-11-30", "2026-11-30"), [ emp ],
      named: { emp => { truck => 140 } }), admin)
    nov30_item = nov30.payroll_items.first
    nov30_item.update!(payment_delivery_method: "paper_check", check_number: "2001")

    generator = PayStubGenerator.new(PayrollItem.find(nov30_item.id))
    expect(generator.statement[:loan_notes]).to contain_exactly(
      include(
        employee_loan_id: truck.id,
        loan_name: "Truck loan",
        kind: "deduction",
        lines: [
          "Includes $100.00 carried from Oct 31, 2026",
          "$140.00 of $200.00 taken; $60.00 carries to your next scheduled payday"
        ]
      ),
      include(
        employee_loan_id: tool.id,
        loan_name: "Tool Loan",
        deduction_label: "Tool Loan",
        kind: "deduction",
        lines: [ "Final payment; loan paid off" ]
      )
    )

    stub_pdf = pdf_text(generator.generate)
    expect(stub_pdf).to include("Includes $100.00 carried from Oct 31, 2026")
    expect(stub_pdf).to include("$140.00 of $200.00 taken; $60.00 carries to your next scheduled payday")
    expect(stub_pdf).to include("Final payment; loan paid off")

    check_pdf = pdf_text(CheckGenerator.new(PayrollItem.find(nov30_item.id), company: co).generate)
    expect(check_pdf).to include("incl. $100.00 carried")
    expect(check_pdf).to include("$60.00 short, carries")
    expect(check_pdf).to include("final payment")
  end
  # A contractor check prints its withheld deductions (#1136); a scheduled
  # loan's note goes under its row once, and a skipped loan's note once below.
  it "prints each loan note once on a contractor check stub, with no repeated deduction rows" do
    contractor = create(:employee, :contractor, company: company, first_name: "Reed", last_name: "Sample")
    contractor_item = create(:payroll_item, company: company, employee: contractor, pay_period: period,
      employment_type: "contractor", gross_pay: 2400, net_pay: 2250, total_deductions: 150,
      withholding_tax: 0, social_security_tax: 0, medicare_tax: 0,
      payment_delivery_method: "paper_check", check_number: "1002")
    truck_type = DeductionType.create!(company: company, name: "Truck loan", category: "post_tax", sub_category: "loan", active: true)
    truck_loan = scheduled_loan!(contractor, actor: actor, name: "Truck loan", deduction_type: truck_type, payment_amount: 100)
    contractor_item.payroll_item_deductions.create!(deduction_type: truck_type, employee_loan: truck_loan, category: "post_tax",
      label: "Truck loan", amount: 150)
    gear_loan = scheduled_loan!(contractor, actor: actor, name: "Gear loan", payment_amount: 50)
    frozen_schedule_line!(item: contractor_item, loan: truck_loan, activation: activation,
      scheduled_amount: 100, carried_in: 50, target: 150, taken: 150,
      carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ])
    frozen_schedule_line!(item: contractor_item, loan: gear_loan, activation: activation,
      scheduled_amount: 50, carried_in: 0, target: 50, taken: 0)

    generator = CheckGenerator.new(PayrollItem.find(contractor_item.id), company: company)
    payload = generator.render_input_payload
    expect(payload.fetch("tax_rows")).to eq([])
    rows = payload.fetch("deduction_rows")
    expect(rows[0..2]).to eq([
      [ "Truck loan", "150.00", "150.00" ],
      [ "  incl. $50.00 carried", "", "" ],
      [ "  Gear loan: not taken, carries", "", "" ]
    ])
    expect(rows.last.map { |cell| cell.fetch(:content) }).to eq([ "TOTAL", "150.00", "150.00" ])
    expect(rows.size).to eq(4)

    # Each stub prints the loan row and its note once.
    text = pdf_text(generator.generate)
    stubs = text.scan("Truck loan").size
    expect(stubs).to be >= 1
    expect(text.scan("incl. $50.00 carried").size).to eq(stubs)
    expect(text.scan("Gear loan: not taken, carries").size).to eq(stubs)
  end

  describe "a worksheet amount on a loan linked to a differently named payroll field" do
    def advance_setup!(schedule:)
      ensure_verified_test_tax_years(2026)
      co, admin = loan_schedule_company!
      emp = sample_employee!(co, "Riley", pay_rate: 25)
      field_def = create(:payroll_field_definition, company: co, name: "Company Advance", kind: "deduction",
        category: "loan", tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 100)
      loan = EmployeeLoan.create!(employee: emp, company: co, name: "Truck loan", payment_amount: 100,
        original_amount: 1_000, opening_balance: 1_000, current_balance: 1_000, balance_as_of: Date.new(2026, 1, 1),
        first_deduction_date: Date.new(2026, 1, 1), status: "active", created_by: admin, deduction_schedule: schedule)
      EmployeePayrollField.create!(employee: emp, payroll_field_definition: field_def, employee_loan: loan, amount: 100, active: true)
      [ co, admin, emp, loan ]
    end

    def expect_reported_once!(run, item, loan, amount)
      report = QuickbooksPayrollReportData.new(run)
      loan_entries = report.deduction_contribution_entries_for_item(item).select { |entry| entry.employee_loan_id == loan.id }
      expect(loan_entries.map { |entry| [ entry.description, entry.employee_amount ] }).to eq([ [ "Truck loan", amount ] ])

      statement = PayStubGenerator.new(PayrollItem.find(item.id)).statement
      loan_rows = statement[:deductions].select { |row| row[:label].in?([ "Truck loan", "Company Advance" ]) }
      expect(loan_rows).to eq([ { label: "Truck loan", amount: amount.to_d, ytd: amount.to_d } ])
      expect(statement[:deductions].sum { |row| row[:amount] }).to eq(item.reload.total_deductions.to_d -
        (item.withholding_tax.to_d + item.social_security_tax.to_d + item.medicare_tax.to_d))
      statement
    end

    it "reports the scheduled loan once and writes its note once (switch on, second payday)" do
      co, admin, emp, loan = advance_setup!(schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
      turn_on_loan_schedules!(co, admin)
      commit_run!(calculate_run!(regular_run!(co, "2026-11-01", "2026-11-15", "2026-11-15"), [ emp ]), admin)
      run = commit_run!(calculate_run!(regular_run!(co, "2026-11-16", "2026-11-30", "2026-11-30"), [ emp ],
        named: { emp => { loan => 60 } }), admin)
      item = run.payroll_items.first

      expect(loan_row(run, emp, loan)).to eq(60)
      statement = expect_reported_once!(run, item, loan, 60.0)
      expect(statement[:loan_notes]).to eq([
        {
          employee_loan_id: loan.id,
          loan_name: "Truck loan",
          deduction_label: "Truck loan",
          kind: "deduction",
          lines: [ "$60.00 of $100.00 taken; $40.00 carries to your next scheduled payday" ]
        }
      ])
    end

    it "reports an every-payday loan once with the switch off" do
      _co, admin, emp, loan = advance_setup!(schedule: LoanSchedules::EVERY_PAYDAY)
      run = commit_run!(calculate_run!(regular_run!(emp.company, "2026-11-16", "2026-11-30", "2026-11-30"), [ emp ],
        named: { emp => { loan => 60 } }), admin)
      item = run.payroll_items.first

      expect(loan_row(run, emp, loan)).to eq(60)
      expect(loan.reload.current_balance.to_d).to eq(940)
      statement = expect_reported_once!(run, item, loan, 60.0)
      expect(statement).not_to have_key(:loan_notes)
    end
  end
end
