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
RSpec.describe "Loan schedules switch-off golden output" do
  include ActiveSupport::Testing::TimeHelpers

  GOLDEN_PATH = Rails.root.join("spec/fixtures/loan_schedules/switch_off_golden.json")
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
      @employees[key] = [ create(:employee, company: @company, first_name: first, last_name: "Golden", pay_rate: 25), hours ]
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
    PDF::Reader.new(StringIO.new(PayStubGenerator.new(item).generate)).pages.map(&:text).join("\n")
  end

  def snapshot
    @period.reload
    items = PayrollItem.where(pay_period_id: @period.id)
    {
      # Operational draft-hours revision column (#861) was added after the
      # loan-schedules golden fixture was recorded and carries no payroll math.
      "pay_period" => @period.attributes.except(*VOLATILE, "worksheet_revision"),
      "payroll_items" => rows(items),
      "payroll_item_deductions" => rows(PayrollItemDeduction.where(payroll_item_id: items.select(:id))),
      "payroll_item_field_entries" => rows(PayrollItemFieldEntry.where(payroll_item_id: items.select(:id))),
      "loans" => loans,
      "loan_transactions" => rows(LoanTransaction.joins(:employee_loan).where(employee_loans: { company_id: @company.id })),
      "intake_fingerprints" => @employees.transform_values do |(employee, _hours)|
        PayrollCalculationContext.intake_setup_fingerprint(employee: employee.reload, rates_on: @period.pay_date)
      end,
      "stubs" => items.reorder(:id).map do |item|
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
      if switch_on
        ModuleSwitch.turn_on!(@company, SCHEDULE_KEY, actor: @actor, expected_id: nil,
          checks: ModuleSwitch::CHECKS.fetch(SCHEDULE_KEY).transform_values { "Golden fixture" })
        expect(ModuleSwitch.on?(@company, SCHEDULE_KEY)).to be(true)
      end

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

  def golden
    JSON.parse(File.read(GOLDEN_PATH))
  end

  def expect_golden(result)
    expected = golden
    expect(result.keys).to eq(expected.keys)
    expected.each { |phase, values| expect(result.fetch(phase)).to eq(values), "#{phase} differs from main" }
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
end
