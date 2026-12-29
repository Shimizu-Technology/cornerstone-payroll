# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

# Loan deduction schedules (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §8):
# with every loan on every payday, payroll output must stay byte-for-byte
# what main produced before the feature existed, with the switch off and
# with it on. The golden file was recorded on main before the schema change:
#
#   LOAN_SCHEDULES_GOLDEN_RECORD=1 bundle exec rspec spec/services/loan_schedules/switch_off_golden_spec.rb
#
# Record it again only on a commit that changes payroll output on purpose,
# never to make this spec pass. Later PRs add their hooks to this file.
#
# The extended scenario (PR 2) covers the calculator through
# PayrollItem#calculate!, an off-cycle run with a worksheet amount, a
# correction run's copied inputs, the three payroll-import loan checks and
# manual payments. It was recorded on main at 96bbd6412, with main's app code
# and schema; main's copy of this spec has no extended example, so recording
# installs this file on the baseline first:
#
#   1. Check out the baseline in its own worktree, for example
#      `git worktree add ../golden-baseline 96bbd6412` (or a later main
#      commit, when output changed on purpose there).
#   2. Copy only this spec file from the PR branch into that checkout:
#      `git -C ../golden-baseline checkout <pr-branch> -- api/spec/services/loan_schedules/switch_off_golden_spec.rb`.
#      Leave the baseline's app code, db/schema.rb, migrations and
#      spec/support as they are. The switch-on examples skip while
#      recording, so the baseline needs no switch.
#   3. In ../golden-baseline/api, load the baseline schema into a scratch
#      test database of its own and run:
#
#        LOAN_SCHEDULES_GOLDEN_RECORD=1 bundle exec rspec spec/services/loan_schedules/switch_off_golden_spec.rb -e extended
#
#   4. Copy spec/fixtures/loan_schedules/switch_off_extended_golden.json back
#      to the PR branch and run this spec there without the variable: both
#      extended examples must pass. Never record on the PR branch itself.
RSpec.describe "Loan schedules switch-off golden output" do
  include ActiveSupport::Testing::TimeHelpers

  GOLDEN_PATH = Rails.root.join("spec/fixtures/loan_schedules/switch_off_golden.json")
  EXTENDED_GOLDEN_PATH = Rails.root.join("spec/fixtures/loan_schedules/switch_off_extended_golden.json")
  SCHEDULE_KEY = "payroll.loan_deduction_schedules"
  # Pinned so the intake fingerprints, which hash row ids, are reproducible.
  ID_BASE = 1_500_000_000
  VOLATILE = %w[created_at updated_at].freeze

  let(:recording) { ENV["LOAN_SCHEDULES_GOLDEN_RECORD"] == "1" }

  # ALTER SEQUENCE ... RESTART is transactional (setval is not), so the
  # example's rollback puts every sequence back where it was.
  def pin_ids!
    connection = ActiveRecord::Base.connection
    connection.select_values(<<~SQL).each do |sequence|
      SELECT format('%I.%I', sequence_schema, sequence_name)
      FROM information_schema.sequences
      WHERE sequence_schema = current_schema()
    SQL
      connection.execute("ALTER SEQUENCE #{sequence} RESTART WITH #{ID_BASE}")
    end
    FactoryBot.rewind_sequences
    Faker::Config.random = Random.new(20_261_208)
  end

  def build_fixture
    create(:tax_table)
    @company = create(:company, name: "Golden Loan Co")
    @actor = create(:user, company: @company, name: "Golden Admin")
    create(:company_pay_schedule, company: @company, confirmed_by: @actor, effective_on: Date.new(2023, 1, 1))
    @period = create(:pay_period, company: @company)

    truck = DeductionType.create!(company: @company, name: "Truck loan", category: "post_tax", sub_category: "loan", active: true)
    tool = DeductionType.create!(company: @company, name: "Tool loan", category: "post_tax", sub_category: "loan", active: true)
    garnish = DeductionType.create!(company: @company, name: "Wage garnishment", category: "post_tax", sub_category: "garnishment", active: true)
    field = create(:payroll_field_definition, company: @company, name: "Payroll loan", kind: "deduction", category: "loan",
      tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 250, show_in_payroll_grid: true)

    @employees = {}
    employee = ->(key, first, hours) do
      # The goldens were recorded with no date of birth; it is part of the
      # hashed setup (PayrollCalculationContext::SCALAR_ATTRIBUTES), so it
      # stays blank here whatever the factory default is.
      @employees[key] = [ create(:employee, company: @company, first_name: first, last_name: "Golden", pay_rate: 25, date_of_birth: nil), hours ]
      @employees[key].first
    end

    # Path 2: a payroll field linked to a balance-tracked loan, capped at its balance.
    ana = employee.call(:field_loan, "Ana", 80)
    ana_loan = EmployeeLoan.create!(employee: ana, company: @company, name: "Field loan", original_amount: 500,
      current_balance: 75, opening_balance: 75, balance_as_of: @period.pay_date, payment_amount: 100,
      first_deduction_date: @period.pay_date, status: "active", created_by: @actor)
    EmployeePayrollField.create!(employee: ana, payroll_field_definition: field, employee_loan: ana_loan, amount: 250, active: true)

    # Path 1: a legacy employee deduction linked to a loan by its deduction type.
    ben = employee.call(:legacy_loan, "Ben", 80)
    EmployeeLoan.create!(employee: ben, company: @company, name: "Truck loan", deduction_type: truck, original_amount: 900,
      current_balance: 900, opening_balance: 900, balance_as_of: Date.new(2024, 1, 1), payment_amount: 40,
      first_deduction_date: Date.new(2024, 1, 1), status: "active", created_by: @actor)
    EmployeeDeduction.create!(employee: ben, deduction_type: truck, amount: 40, is_percentage: false, active: true)

    # Path 3: a per-paycheck worksheet override of a recurring deduction with no balance.
    uniform = DeductionType.create!(company: @company, name: "Uniform loan", category: "post_tax", sub_category: "loan", active: true)
    cora = employee.call(:named_loan, "Cora", 80)
    @named_loan = EmployeeLoan.create!(employee: cora, company: @company, name: "Uniform loan", deduction_type: uniform,
      tracking_mode: "recurring_no_balance", payment_amount: 50, first_deduction_date: Date.new(2024, 1, 1), status: "active",
      created_by: @actor)
    EmployeeDeduction.create!(employee: cora, deduction_type: uniform, amount: 50, is_percentage: false, active: true)

    # The direct one-time loan amount on the worksheet.
    employee.call(:direct_amount, "Dev", 80)

    # Net-pay floor: the loan and a garnishment don't both fit. The loan is
    # taken in full and the garnishment is cut to what's left.
    eve = employee.call(:floor, "Eve", 6)
    EmployeeLoan.create!(employee: eve, company: @company, name: "Tool loan", deduction_type: tool, original_amount: 400,
      current_balance: 400, opening_balance: 400, balance_as_of: Date.new(2024, 1, 1), payment_amount: 120,
      first_deduction_date: Date.new(2024, 1, 1), status: "active", created_by: @actor)
    EmployeeDeduction.create!(employee: eve, deduction_type: tool, amount: 120, is_percentage: false, active: true)
    EmployeeDeduction.create!(employee: eve, deduction_type: garnish, amount: 60, is_percentage: false, active: true)
  end

  def calculate!
    items = @employees.transform_values do |(employee, hours)|
      create(:payroll_item, employee: employee, company: @company, pay_period: @period, pay_rate: 25, hours_worked: hours)
    end
    @items = items.to_h do |key, item|
      employee = @employees.fetch(key).first
      item.named_loan_payments = { @named_loan.id.to_s => 30 } if key == :named_loan
      item.loan_deduction = 20 if key == :direct_amount
      PayrollCalculator.for(employee, item).calculate
      item.save!
      [ key, item ]
    end
    @period.update!(status: "calculated")
  end

  def rows(relation)
    relation.reorder(:id).map { |row| row.attributes.except(*VOLATILE) }
  end

  def loans
    # The column is new; on every payday it is the old behavior and stays out of the comparison.
    EmployeeLoan.where(company_id: @company.id).reorder(:id).map do |loan|
      expect(loan.attributes.fetch("deduction_schedule", "every_payday")).to eq("every_payday") unless recording
      loan.attributes.except(*VOLATILE, "deduction_schedule")
    end
  end

  def stub_text(item)
    pages = PDF::Reader.new(StringIO.new(PayStubGenerator.new(item).generate)).pages
    # Recording runs this file on an older commit without PdfText. Its
    # pdf-reader 2.15.1 reads the text PdfText reproduces.
    pages.map { |page| defined?(PdfText) ? PdfText.text(page) : page.text }.join("\n")
  end

  def snapshot(period = @period, stubs: true)
    period.reload
    items = PayrollItem.where(pay_period_id: period.id)
    {
      # Operational draft-hours revision column (#861) was added after the
      # loan-schedules golden fixture was recorded and carries no payroll math.
      "pay_period" => period.attributes.except(*VOLATILE, "worksheet_revision"),
      # The certified-calculated marker columns are new (certified payroll CP-1.3a); nil without the module, so they stay out of the comparison.
      "payroll_items" => rows(items).map { |row| row.except("certified_calculated_at", "certified_calculated_switch_id") },
      "payroll_item_deductions" => rows(PayrollItemDeduction.where(payroll_item_id: items.select(:id))),
      "payroll_item_field_entries" => rows(PayrollItemFieldEntry.where(payroll_item_id: items.select(:id))),
      "loans" => loans,
      "loan_transactions" => rows(LoanTransaction.joins(:employee_loan).where(employee_loans: { company_id: @company.id })),
      "intake_fingerprints" => @employees.transform_values do |(employee, _hours)|
        PayrollCalculationContext.intake_setup_fingerprint(employee: employee.reload, rates_on: period.pay_date)
      end,
      "stubs" => !stubs ? [] : items.reorder(:id).map do |item|
        generator = PayStubGenerator.new(item)
        {
          "statement" => JSON.parse(generator.statement.to_json),
          "employee_payroll_fingerprint" => generator.send(:employee_payroll_fingerprint),
          "pdf_text" => stub_text(item)
        }
      end
    }
  end

  def run_scenario(switch_on:)
    travel_to(Time.utc(2024, 1, 20, 2)) do
      pin_ids!
      build_fixture
      turn_on_switch! if switch_on

      result = { "setup_intake_fingerprints" => @employees.transform_values do |(employee, _hours)|
        PayrollCalculationContext.intake_setup_fingerprint(employee: employee, rates_on: @period.pay_date)
      end }
      calculate!
      result["calculated"] = snapshot
      lifecycle = PayPeriodLifecycleService.new(pay_period: @period, actor: @actor)
      lifecycle.approve!
      lifecycle.commit!
      result["committed"] = snapshot
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: @period.reload, actor: @actor, reason: "Golden void")
      result["voided"] = snapshot
      scrub(JSON.parse(result.to_json))
    end
  end

  # Global reference rows (annual retirement limits) are seeded before the ids
  # are pinned, so their ids depend on what ran earlier.
  def scrub(value)
    case value
    when Hash
      value.to_h { |key, child| [ key, key == "annual_limit" && child.is_a?(Hash) ? scrub(child.except("id")) : scrub(child) ] }
    when Array then value.map { |child| scrub(child) }
    else value
    end
  end

  def turn_on_switch!
    ModuleSwitch.turn_on!(@company, SCHEDULE_KEY, actor: @actor, expected_id: nil,
      checks: ModuleSwitch::CHECKS.fetch(SCHEDULE_KEY).transform_values { "Golden fixture" })
    expect(ModuleSwitch.on?(@company, SCHEDULE_KEY)).to be(true)
  end

  # What the three payroll-import services say about each employee's loans.
  def import_checks
    rows = {
      field_loan: { loan_deduction: 100, installment_payment: 100, installment_beginning_balance: 75 },
      legacy_loan: { loan_deduction: 40, installment_payment: 40, installment_beginning_balance: 900 },
      named_loan: { loan_deduction: 50, recurring_loan_deduction: 50 },
      direct_amount: { loan_deduction: 20, one_payroll_deduction: 20 },
      floor: { loan_deduction: 120, installment_payment: 120, installment_beginning_balance: 400 }
    }
    @employees.to_h do |key, (employee, _hours)|
      employee.reload
      restore = PayrollImport::AddBackRestore.new(pay_period: @period, employee: employee, actor: @actor)
      [ key, {
        "reconciliation" => PayrollImport::LoanReconciliation.new(employee: employee, pay_date: @period.pay_date,
          source_row: rows.fetch(key)).call,
        "configured_loan_due" => PayrollImport::ImportService.new(@period, actor: @actor).send(:configured_loan_due?, employee),
        "add_back_amounts" => employee.employee_loans.order(:id).map { |loan| restore.send(:scheduled_amount, loan).to_s }
      } ]
    end
  end

  # The same paychecks as calculate!, through PayrollItem#calculate!.
  def calculate_items!(period)
    @employees.each do |key, (employee, hours)|
      item = create(:payroll_item, employee: employee, company: @company, pay_period: period, pay_rate: 25, hours_worked: hours)
      item.named_loan_payments = { @named_loan.id.to_s => 30 } if key == :named_loan
      item.loan_deduction = 20 if key == :direct_amount
      item.calculate!
    end
    period.update!(status: "calculated")
  end

  def ledger_rows
    { "loans" => loans,
      "loan_transactions" => rows(LoanTransaction.joins(:employee_loan).where(employee_loans: { company_id: @company.id })) }
  end

  def run_extended_scenario(switch_on:)
    travel_to(Time.utc(2024, 1, 20, 2)) do
      pin_ids!
      build_fixture
      turn_on_switch! if switch_on
      result = { "imports" => import_checks }
      calculate_items!(@period)
      result["calculated"] = snapshot
      lifecycle = PayPeriodLifecycleService.new(pay_period: @period, actor: @actor)
      lifecycle.approve!
      lifecycle.commit!
      result["committed"] = snapshot

      # Off-cycle: recurring items off, so only the worksheet amount (path 3) builds a loan row.
      bonus = create(:pay_period, company: @company, start_date: @period.start_date, end_date: @period.end_date,
        pay_date: @period.pay_date, run_purpose: "bonus", includes_recurring_items: false, includes_base_salary: false)
      employee = @employees.fetch(:named_loan).first
      item = create(:payroll_item, employee: employee, company: @company, pay_period: bonus, pay_rate: 25, hours_worked: 0, bonus: 300)
      item.named_loan_payments = { @named_loan.id.to_s => 30 }
      item.calculate!
      result["off_cycle"] = snapshot(bonus)

      # Void, then a correction run with the copied inputs, recalculated.
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: @period.reload, actor: @actor, reason: "Golden void")
      correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: @period.reload, actor: @actor,
        reason: "Golden correction")
      # Stubs need calculated rows; the copy has inputs only.
      result["correction_copied"] = snapshot(correction, stubs: false)
      correction.payroll_items.order(:id).each { |copied| copied.calculate! }
      result["correction_calculated"] = snapshot(correction)

      # Manual ledger writes.
      @employees.fetch(:legacy_loan).first.employee_loans.first.record_payment!(amount: 15.to_d, notes: "Golden cash", recorded_by: @actor)
      @employees.fetch(:floor).first.employee_loans.first.mark_paid_off!(recorded_by: @actor)
      result["manual"] = ledger_rows
      scrub(JSON.parse(result.to_json))
    end
  end

  def golden(path = GOLDEN_PATH)
    JSON.parse(File.read(path))
  end

  # #1334 workaround: remove when #1376 lands. The pay stub reads a
  # paycheck's deductions without an ORDER BY, so after enough other specs
  # have churned those tables, two deduction lines can come back swapped: in
  # the stub's statement, in its PDF text and in its payroll fingerprint, which
  # hashes them in read order. Each phase is compared exactly first. On a
  # mismatch, only a stub whose statement deductions are the golden's in
  # another order is put back into the golden's order (its deduction rows in
  # the PDF, nothing else there) and only that stub's fingerprint is taken
  # from the golden. The phase is then compared exactly again, so every other
  # stub's fingerprint, every heading, tax row and amount, and the id-ordered
  # rows still have to match.
  def expect_golden(result, path = GOLDEN_PATH)
    expected = golden(path)
    expect(result.keys).to eq(expected.keys)
    expected.each do |phase, values|
      actual = result.fetch(phase)
      next if actual == values

      expect(in_golden_deduction_order(actual, values)).to eq(values), "#{phase} differs from main"
    end
  end

  def in_golden_deduction_order(actual, expected)
    stubs, golden_stubs = actual.try(:[], "stubs"), expected.try(:[], "stubs")
    return actual unless stubs.is_a?(Array) && golden_stubs.is_a?(Array) && stubs.size == golden_stubs.size

    actual.merge("stubs" => stubs.zip(golden_stubs).map { |stub, golden_stub| permuted_stub_in_golden_order(stub, golden_stub) })
  end

  # The stub as the golden has it when its deductions are only reordered;
  # otherwise the stub unchanged, so any other difference still fails.
  def permuted_stub_in_golden_order(stub, golden_stub)
    deductions = stub.dig("statement", "deductions")
    golden_deductions = golden_stub.dig("statement", "deductions")
    sorted = ->(rows) { rows.sort_by { |row| row.sort.to_s } }
    return stub unless deductions.is_a?(Array) && golden_deductions.is_a?(Array) && deductions != golden_deductions &&
      sorted.call(deductions) == sorted.call(golden_deductions)

    labels = golden_deductions.map { |row| row.fetch("label") }
    stub.merge("statement" => stub["statement"].merge("deductions" => golden_deductions),
      "pdf_text" => deduction_rows_in_golden_order(stub.fetch("pdf_text"), golden_stub.fetch("pdf_text"), labels),
      "employee_payroll_fingerprint" => golden_stub["employee_payroll_fingerprint"])
  end

  # Only the lines that start with one of the stub's deduction labels move:
  # into the golden's order, in the places this text has them. Headings, tax
  # rows and blank lines stay where they are.
  def deduction_rows_in_golden_order(text, golden_text, labels)
    row = ->(line) { labels.any? { |label| line.strip == label || line.strip.start_with?("#{label} ") } }
    lines, golden_rows = text.split("\n", -1), golden_text.split("\n", -1).select(&row)
    places = lines.each_index.select { |index| row.call(lines[index]) }
    return text unless places.map { |index| lines[index] }.sort == golden_rows.sort

    places.zip(golden_rows).each { |index, line| lines[index] = line }
    lines.join("\n")
  end

  describe "the #1334 workaround (remove when #1376 lands)" do
    let(:expected) { golden(EXTENDED_GOLDEN_PATH).fetch("calculated") }
    let(:index) { expected.fetch("stubs").index { |stub| stub.dig("statement", "deductions").size > 1 } }

    def swap(lines, first, second)
      a, b = lines.index { |line| line.strip.start_with?(first) }, lines.index { |line| line.strip.start_with?(second) }
      lines[a], lines[b] = lines[b], lines[a]
      lines
    end

    # What CI saw: two deduction rows swapped in the statement and the PDF,
    # and the fingerprint they were hashed into.
    def permuted
      labels = expected.dig("stubs", index, "statement", "deductions").map { |row| row["label"] }
      JSON.parse(expected.to_json).tap do |phase|
        stub = phase.dig("stubs", index)
        stub["statement"]["deductions"].reverse!
        stub["pdf_text"] = swap(stub["pdf_text"].split("\n", -1), labels.first, labels.last).join("\n")
        stub["employee_payroll_fingerprint"] = "0" * 64
      end
    end

    def mutate(phase, stub_index = index)
      JSON.parse(phase.to_json).tap { |copy| yield copy.dig("stubs", stub_index) }
    end

    it "accepts only reordered deduction rows, with that stub's fingerprint" do
      expect(in_golden_deduction_order(permuted, expected)).to eq(expected)
    end

    it "still fails a fingerprint change on a stub whose deductions aren't reordered" do
      other = expected.fetch("stubs").index { |stub| stub.dig("statement", "deductions").size == 1 }
      changed = mutate(permuted, other) { |stub| stub["employee_payroll_fingerprint"] = "f" * 64 }
      expect(in_golden_deduction_order(changed, expected)).not_to eq(expected)
    end

    it "still fails a moved column heading, swapped tax rows or a changed deduction amount" do
      heading = mutate(permuted) do |stub|
        lines = stub["pdf_text"].split("\n", -1)
        at = lines.index { |line| line.strip.start_with?("Description") }
        lines.insert(at + 2, lines.delete_at(at))
        stub["pdf_text"] = lines.join("\n")
      end
      taxes = mutate(permuted) { |stub| stub["pdf_text"] = swap(stub["pdf_text"].split("\n", -1), "Social Security", "Medicare").join("\n") }
      amount = mutate(permuted) { |stub| stub["statement"]["deductions"].first["amount"] = "0.01" }
      [ heading, taxes, amount ].each { |changed| expect(in_golden_deduction_order(changed, expected)).not_to eq(expected) }
    end
  end

  it "matches the output recorded on main with the switch off" do
    result = run_scenario(switch_on: false)
    expect(result.dig("calculated", "payroll_item_deductions").size).to be >= 4
    expect(result.dig("committed", "loan_transactions")).not_to be_empty
    expect(result.dig("voided", "loan_transactions").size).to be > result.dig("committed", "loan_transactions").size

    if recording
      FileUtils.mkdir_p(GOLDEN_PATH.dirname)
      File.write(GOLDEN_PATH, "#{JSON.pretty_generate(result)}\n")
    else
      expect_golden(result)
    end
  end

  it "matches the same output with the switch on and every loan on every payday" do
    skip "recorded on main, where the switch doesn't exist yet" if recording

    expect_golden(run_scenario(switch_on: true))
  end

  it "matches main on the extended calculator, off-cycle, correction, import and manual paths with the switch off" do
    result = run_extended_scenario(switch_on: false)
    expect(result.dig("off_cycle", "payroll_item_deductions")).not_to be_empty
    expect(result.dig("correction_calculated", "payroll_items")).not_to be_empty

    if recording
      File.write(EXTENDED_GOLDEN_PATH, "#{JSON.pretty_generate(result)}\n")
    else
      expect_golden(result, EXTENDED_GOLDEN_PATH)
    end
  end

  it "matches the extended output with the switch on and every loan on every payday" do
    skip "recorded on main, where the switch doesn't exist yet" if recording

    expect_golden(run_extended_scenario(switch_on: true), EXTENDED_GOLDEN_PATH)
  end
end
