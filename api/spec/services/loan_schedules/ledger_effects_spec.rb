# frozen_string_literal: true

require "rails_helper"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.1, §3.5, §6.4 (R2-S2, R3-S2):
# what payments, payoffs, stops and edits do to a carried amount.
RSpec.describe "Scheduled loan ledger effects" do
  before { ensure_verified_test_tax_years(2026) }

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:actor) { setup.last }
  let(:employee) { sample_employee!(company, "Lane") }

  before { turn_on_loan_schedules!(company, actor) }

  def semimonthly(pay)
    pay = Date.iso8601(pay)
    start = pay.day == 15 ? pay.change(day: 1) : pay.change(day: 16)
    regular_run!(company, start.iso8601, pay.iso8601, pay.iso8601)
  end

  def switch_every_payday!(loan)
    LoanSchedules.with_open_switch!(company) { loan.reload.update!(deduction_schedule: LoanSchedules::EVERY_PAYDAY) }
  end

  describe "a void after the loan moved to every payday (sequence 12, R2-S2)" do
    let(:loan) { legacy_scheduled_loan!(employee, actor: actor, balance: 500) }

    before do
      loan
      commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
      @oct31 = commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ]), actor)
      switch_every_payday!(loan)
      void_run!(@oct31, actor)
      expect(owed(loan)).to eq(100)
      expect(loan.reload.current_balance).to eq(500)
    end

    it "keeps owed ≤ balance as every-payday payroll payments run the balance down, then clears it on payoff" do
      expect(LoanSchedules::LoanSettings.detail(loan.reload)[:warnings].first[:code]).to eq("carried_on_every_payday")
      4.times do |index|
        run = commit_run!(calculate_run!(semimonthly(%w[2026-11-15 2026-11-30 2026-12-15 2026-12-31][index]), [ employee ]), actor)
        expect(loan_row(run, employee, loan)).to eq(100)
        expect(owed(loan)).to be <= loan.reload.current_balance
      end
      expect(loan.reload.current_balance).to eq(100)
      expect(owed(loan)).to eq(100)

      loan.mark_paid_off!(recorded_by: actor)
      expect(loan.reload).to have_attributes(current_balance: 0, status: "paid_off")
      expect(owed(loan)).to eq(0)
    end

    it "waives a carry on the every-payday loan" do
      LoanSchedules::Waiver.call(loan: loan.reload, actor: actor, reason: "Synthetic hardship waiver")
      expect(owed(loan)).to eq(0)
      expect(AuditLog.where(action: "employee_loans#waive_scheduled_carry", record_id: loan.id).count).to eq(1)
    end

    it "collects what is left on the next scheduled payday after switching back, never above the balance" do
      LoanSchedules.with_open_switch!(company) do
        loan.reload.update!(deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
      end
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      expect(loan_row(nov30, employee, loan)).to eq(200)
      expect(owed(loan)).to eq(0)
      expect(loan.reload.current_balance).to eq(300)
    end

    it "still lets staff record cash, pay off and edit the amount after the switch is turned off (R3-S2)" do
      activation = CompanyModuleSwitch.open.find_by!(company: company, key: LoanSchedules::SCHEDULE_KEY)
      LoanSchedules::Waiver.call(loan: loan.reload, actor: actor, reason: "Synthetic hardship waiver")
      ModuleSwitch.turn_off!(company, LoanSchedules::SCHEDULE_KEY, actor: actor, expected_id: activation.id, reason: "Synthetic turn off")

      # A scheduled payroll committed before the switch was turned off is voided afterwards.
      other = legacy_scheduled_loan!(employee, actor: actor, name: "Phone loan", balance: 300, schedule: LoanSchedules::EVERY_PAYDAY)
      LoanSchedules::Ledger.append!(other, entry_type: "due", amount: 50, due_month: Date.new(2026, 10, 1),
        slot_pay_date: Date.new(2026, 10, 31), pay_period: @oct31)
      expect(owed(other)).to eq(50)

      other.reload.record_payment!(amount: 280.to_d, recorded_by: actor, notes: "Cash")
      expect(other.reload.current_balance).to eq(20)
      expect(owed(other)).to eq(20)
      LoanSchedules::LoanSettings.with_write_locks(company: company, loan: other, attributes: { payment_amount: 10 }) do
        other.reload.update!(payment_amount: 10)
      end
      other.reload.mark_paid_off!(recorded_by: actor)
      expect(owed(other)).to eq(0)
      expect(other.reload.status).to eq("paid_off")
    end
  end

  describe "manual payments and payoffs on a scheduled loan (§6.4)" do
    let(:loan) { legacy_scheduled_loan!(employee, actor: actor, balance: 500) }

    before do
      loan
      commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
      expect(owed(loan)).to eq(100)
    end

    it "applies a checked payment to the carry, up to what it actually took" do
      loan.reload.record_payment!(amount: 60.to_d, recorded_by: actor)
      expect(owed(loan)).to eq(40)
      expect(loan.reload.current_balance).to eq(440)
    end

    it "leaves the carry on an unchecked payment unless the balance falls below it" do
      loan.reload.record_payment!(amount: 60.to_d, recorded_by: actor, apply_to_carried: false)
      expect(owed(loan)).to eq(100)
      loan.reload.record_payment!(amount: 380.to_d, recorded_by: actor, apply_to_carried: false)
      expect(loan.reload.current_balance).to eq(60)
      expect(owed(loan)).to eq(60)
    end

    it "applies min(actual, owed) when the payment is more than the balance (R2-N4)" do
      loan.reload.record_payment!(amount: 900.to_d, recorded_by: actor)
      expect(loan.reload).to have_attributes(current_balance: 0, status: "paid_off")
      expect(owed(loan)).to eq(0)
      expect(EmployeeLoanScheduleEntry.where(employee_loan_id: loan.id, entry_type: "payment").last.amount).to eq(100)
    end

    it "clears the carry when the loan is marked paid off" do
      loan.reload.mark_paid_off!(recorded_by: actor)
      expect(owed(loan)).to eq(0)
    end

    it "refuses to move the first deduction date later, or leave the schedule, while an amount is carried (R2-B2, R3-S5)" do
      expect { loan.reload.update!(first_deduction_date: Date.new(2026, 12, 1)) }
        .to raise_error(ActiveRecord::RecordInvalid, /Truck loan has \$100.00 carried.*first deduction date later/)
      expect { loan.reload.update!(deduction_schedule: LoanSchedules::EVERY_PAYDAY) }
        .to raise_error(ActiveRecord::RecordInvalid, /switching it to every payday/)
      expect(loan.reload.update(notes: "Other edits still save")).to be(true)
    end

    it "counts setting a blank first deduction date as moving it later" do
      loan.update_columns(first_deduction_date: nil)
      expect { loan.reload.update!(first_deduction_date: Date.new(2026, 1, 1)) }
        .to raise_error(ActiveRecord::RecordInvalid, /first deduction date later/)
    end
  end

  describe "stopping a recurring deduction (§6.4, Q6)" do
    it "is refused while an amount is carried" do
      loan = legacy_scheduled_loan!(employee, actor: actor, tracking_mode: "recurring_no_balance", amount: 50)
      commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
      expect { loan.reload.stop!(actor: actor, reason: "Synthetic stop") }
        .to raise_error(ArgumentError, "Truck loan has $50.00 carried. Collect it on a payroll or waive it before stopping.")
      LoanSchedules::Waiver.call(loan: loan.reload, actor: actor, reason: "Synthetic waiver before stop")
      expect { loan.reload.stop!(actor: actor, reason: "Synthetic stop") }.not_to raise_error
    end
  end

  describe "eligibility (R2-B2)" do
    it "gives a loan before its first deduction date no line, no due and no carry" do
      loan = legacy_scheduled_loan!(employee, actor: actor, first_deduction_date: Date.new(2026, 12, 1))
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      expect(PayrollItemLoanScheduleLine.where(pay_period_id: nov30.id, employee_loan_id: loan.id)).to be_empty
      expect(loan.schedule_entries).to be_empty
    end

    it "gives a loan whose payroll field ended no line" do
      field = create(:payroll_field_definition, company: company, name: "Payroll loan", kind: "deduction", category: "loan",
        tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 100, show_in_payroll_grid: true)
      loan = EmployeeLoan.create!(employee: employee, company: company, name: "Field loan", original_amount: 500, current_balance: 500,
        opening_balance: 500, balance_as_of: Date.new(2026, 1, 1), payment_amount: 100, first_deduction_date: Date.new(2026, 1, 1),
        status: "active", created_by: actor, deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan, amount: 100, active: true,
        end_date: Date.new(2026, 11, 20))
      expect(LoanSchedules.eligible?(loan, pay_date: Date.new(2026, 11, 15))).to be(true)
      expect(LoanSchedules.eligible?(loan, pay_date: Date.new(2026, 11, 30))).to be(false)
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
      expect(PayrollItemLoanScheduleLine.where(pay_period_id: nov30.id)).to be_empty
    end

    it "requires an active payroll field for a contractor, never a legacy deduction alone" do
      contractor = create(:employee, company: company, first_name: "Morgan", last_name: "Sample", employment_type: "contractor",
        pay_rate: 25)
      loan = legacy_scheduled_loan!(contractor, actor: actor)
      expect(LoanSchedules.eligible?(loan, pay_date: Date.new(2026, 11, 30))).to be(false)
      expect(LoanSchedules.eligible?(loan, pay_date: Date.new(2026, 11, 30), contractor: false)).to be(true)
    end
  end
end
