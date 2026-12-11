# frozen_string_literal: true

require "rails_helper"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.1, §5.3 (B1, B6, R2-S3, R2-S4):
# how the calculator, worksheet options and the configuration guard treat a
# scheduled loan.
RSpec.describe "Scheduled loans in payroll calculation" do
  before { ensure_verified_test_tax_years(2026) }

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:actor) { setup.last }
  let(:employee) { sample_employee!(company, "Nico") }

  def semimonthly(pay)
    pay = Date.iso8601(pay)
    start = pay.day == 15 ? pay.change(day: 1) : pay.change(day: 16)
    regular_run!(company, start.iso8601, pay.iso8601, pay.iso8601)
  end

  context "with the switch on" do
    before { turn_on_loan_schedules!(company, actor) }

    let(:loan) { legacy_scheduled_loan!(employee, actor: actor) }

    it "rejects a worksheet amount above the target, and a positive one on a payday that isn't scheduled" do
      loan
      nov15 = semimonthly("2026-11-15")
      expect { calculate_run!(nov15, [ employee ], named: { employee => { loan => 50 } }) }
        .to raise_error(/Truck loan deducts on the second payday of each month; this payroll isn't one\./)
      commit_run!(calculate_run!(nov15, [ employee ]), actor)
      expect { calculate_run!(semimonthly("2026-11-30"), [ employee ], named: { employee => { loan => 150 } }) }
        .to raise_error(/Truck loan: at most \$100\.00 can be taken this payday \(scheduled \$100\.00\)\./)
    end

    it "names the split in the worksheet limit when an amount is carried" do
      loan
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      expect { calculate_run!(semimonthly("2026-11-30"), [ employee ], named: { employee => { loan => 250 } }) }
        .to raise_error(/at most \$200\.00 can be taken this payday \(scheduled \$100\.00 \+ carried \$100\.00\)/)
    end

    it "shows worksheet options from the line: not deducted with the next payday, then the carried target (R2-S4)" do
      loan
      nov15 = semimonthly("2026-11-15")
      create(:payroll_item, pay_period: nov15, employee: employee, company: company)
      option = NamedPayrollLoanInput.options(nov15).find { |row| row[:loan_id] == loan.id }
      expect(option).to include(eligible: true, unavailable_reason: nil, scheduled_amount: 0.0, slot_status: "not_scheduled",
        target: 0.0, next_scheduled_payday: "2026-11-30", deduction_schedule: "second_payday_of_month")

      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
      option = NamedPayrollLoanInput.options(nov30).find { |row| row[:loan_id] == loan.id }
      expect(option).to include(slot_status: "scheduled", line_scheduled_amount: 100.0, carried_amount: 100.0, target: 200.0,
        taken: 200.0, short: 0.0, carried_from: [ { "pay_date" => "2026-10-31", "amount" => "100.00" } ])
    end

    it "asks a payroll field linked to the loan for the target and rejects a manual field amount above it (path 2)" do
      field = create(:payroll_field_definition, company: company, name: "Payroll loan", kind: "deduction", category: "loan",
        tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 100, show_in_payroll_grid: true)
      field_loan = EmployeeLoan.create!(employee: employee, company: company, name: "Field loan", original_amount: 500,
        current_balance: 500, opening_balance: 500, balance_as_of: Date.new(2026, 1, 1), payment_amount: 100,
        first_deduction_date: Date.new(2026, 1, 1), status: "active", created_by: actor,
        deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: field_loan, amount: 100, active: true)

      nov15 = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      expect(loan_row(nov15, employee, field_loan)).to eq(0)
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
      expect(loan_row(nov30, employee, field_loan)).to eq(100)
      expect(schedule_line(nov30, field_loan)).to have_attributes(target: 100, taken: 100)

      entry = PayrollItem.find_by!(pay_period_id: nov30.id, employee_id: employee.id).payroll_item_field_entries.find_by!(payroll_field_definition: field)
      entry.update!(source: "manual", metadata: entry.metadata.merge("loan_requested_amount" => "150.00"))
      expect { calculate_run!(nov30, [ employee ]) }.to raise_error(/Field loan: at most \$100\.00 can be taken this payday/)
      entry.update!(metadata: entry.metadata.merge("loan_requested_amount" => "40.00"))
      commit_run!(calculate_run!(nov30, [ employee ]), actor)
      expect(schedule_line(nov30, field_loan)).to have_attributes(target: 100, requested: 40, taken: 40)
      expect(owed(field_loan)).to eq(60)
    end

    it "cuts a catch-up before a pre-tax field, so taxable wages don't change (B6)" do
      definition = persist_legacy_configuration(PayrollFieldDefinition, company: company, name: "Medical Premium", kind: "deduction",
        tax_treatment: "pre_tax_deduction", category: "insurance", amount_type: "fixed", default_amount: 40, active: true)
      persist_legacy_configuration(EmployeePayrollField, employee: employee, payroll_field_definition: definition, amount: 40, active: true)
      loan
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ], hours: { employee => 9 })
      item = PayrollItem.find_by!(pay_period_id: nov30.id, employee_id: employee.id)
      premium = item.payroll_item_field_entries.find_by!(payroll_field_definition: definition)
      expect(premium.amount).to eq(40)
      expect(item.fit_taxable_wages.to_d).to eq(item.gross_pay.to_d - 40)
      expect(item.net_pay).to eq(0)
      expect(schedule_line(nov30, loan).taken).to be < 200
    end

    it "keeps a scheduled loan's snapshot keys, and every-payday rows keep exactly five (§5.4)" do
      loan
      control = legacy_scheduled_loan!(employee, actor: actor, name: "Tool loan", amount: 25, schedule: LoanSchedules::EVERY_PAYDAY)
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
      item = PayrollItem.find_by!(pay_period_id: nov30.id, employee_id: employee.id)
      scheduled = item.payroll_item_deductions.find_by!(employee_loan_id: loan.id).loan_schedule_snapshot
      expect(scheduled).to include("deduction_schedule" => "second_payday_of_month", "target" => "100.00",
        "slot" => include("status" => "scheduled", "month" => "2026-11-01"))
      expect(item.payroll_item_deductions.find_by!(employee_loan_id: control.id).loan_schedule_snapshot.keys.sort)
        .to eq(%w[default first_deduction_date payment_amount scheduled_request tracking_mode])
    end

    it "commits a floor-cut scheduled loan beside a direct loan amount (B2 guard)" do
      loan
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ], hours: { employee => 3 },
        loan_deduction: { employee => 5 }), actor)
      line = schedule_line(nov30, loan)
      # The guard's B2 case: the direct amount stays and the loan is cut, not dropped.
      expect(PayrollItem.find_by!(pay_period_id: nov30.id, employee_id: employee.id).loan_deduction).to eq(5)
      expect(line.taken).to be_positive
      expect(line.taken).to be < line.target
      expect(line.taken).to eq(loan_row(nov30, employee, loan))
      expect(owed(loan)).to eq(100 - line.taken)
    end

    # Issue #1119: the every-payday floor-cut record leaves scheduled loans to
    # their line, which records the cut and carries it.
    it "keeps a scheduled loan the floor cuts to $0 out of the every-payday floor-cut record" do
      loan
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ], hours: { employee => 1 },
        loan_deduction: { employee => 50 })
      item = PayrollItem.find_by!(pay_period_id: nov30.id, employee_id: employee.id)
      expect(item.net_pay).to eq(0)
      expect(item.payroll_item_deductions.where(employee_loan_id: loan.id)).to be_empty
      expect(item.floor_capped_loan_payments).to be_empty

      commit_run!(nov30, actor)
      expect(schedule_line(nov30, loan).taken).to eq(0)
      expect(owed(loan)).to eq(100)
    end

    it "never consults the schedule on a historical recalculation" do
      loan
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
      item = PayrollItem.find_by!(pay_period_id: nov30.id, employee_id: employee.id)
      calculator = PayrollCalculator.for(employee, item, calculation_context: item.calculation_context_snapshot)
      expect(LoanSchedules::RunContext).not_to receive(:new)
      calculator.calculate
      expect(calculator.loan_schedule_lines).to be_nil
    end

    it "excludes contractors from the collect path (§5.3 step 7)" do
      contractor = create(:employee, company: company, first_name: "Oak", last_name: "Sample", employment_type: "contractor", pay_rate: 25)
      field = create(:payroll_field_definition, company: company, name: "Contractor loan", kind: "deduction", category: "loan",
        tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 100, show_in_payroll_grid: true)
      contractor_loan = EmployeeLoan.create!(employee: contractor, company: company, name: "Contractor loan", original_amount: 500,
        current_balance: 500, opening_balance: 500, balance_as_of: Date.new(2026, 1, 1), payment_amount: 100,
        first_deduction_date: Date.new(2026, 1, 1), status: "active", created_by: actor,
        deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
      EmployeePayrollField.create!(employee: contractor, payroll_field_definition: field, employee_loan: contractor_loan, amount: 100, active: true)
      LoanSchedules::Ledger.append!(contractor_loan, entry_type: "due", amount: 100, due_month: Date.new(2026, 10, 1),
        slot_pay_date: Date.new(2026, 10, 31), pay_period: semimonthly("2026-10-31"))
      bonus = regular_run!(company, "2026-11-01", "2026-11-06", "2026-11-06", run_purpose: "bonus", includes_recurring_items: false,
        includes_base_salary: false)
      decide!(bonus, actor, "collect_carried_on_run")
      line = LoanSchedules::RunContext.new(bonus.reload).line_for(contractor_loan, contractor: true)
      expect(line).to have_attributes(slot_status: "not_scheduled", target: 0)
    end
  end

  context "with the switch off" do
    it "fails closed for a scheduled loan instead of deducting every payday (§5.1)" do
      legacy_scheduled_loan!(employee, actor: actor)
      expect { calculate_run!(semimonthly("2026-11-30"), [ employee ]) }
        .to raise_error(/Truck loan deducts on the second payday of each month, but scheduled loan deductions are off for this client\./)
    end

    it "leaves every-payday loans exactly as today, with no lines" do
      control = legacy_scheduled_loan!(employee, actor: actor, name: "Tool loan", amount: 25, schedule: LoanSchedules::EVERY_PAYDAY)
      run = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      expect(loan_row(run, employee, control)).to eq(25)
      expect(PayrollItemLoanScheduleLine.count).to eq(0)
      expect(EmployeeLoanScheduleEntry.count).to eq(0)
    end
  end
end
