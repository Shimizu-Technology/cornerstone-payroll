# frozen_string_literal: true

require "rails_helper"

# Regressions from the adversarial money review of PR 2 (#1128 at 884da95):
# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.5, §4.1–§4.3, §4.6, §5.5, §6.3.
# Each scenario failed before its fix.
RSpec.describe "Scheduled loan review regressions" do
  before { ensure_verified_test_tax_years(2026) }

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:actor) { setup.last }

  def d(value) = Date.iso8601(value)

  def semimonthly(pay, co: company)
    pay = d(pay)
    start = pay.day == 15 ? pay.change(day: 1) : pay.change(day: 16)
    regular_run!(co, start.iso8601, pay.iso8601, pay.iso8601)
  end

  def reopen_unpaid!(run, reason)
    PayPeriodCorrectionService.reopen_unpaid!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
      pay_period: run.reload, actor: actor, reason: reason)
  end

  def move_pay_date!(run, date)
    PayPeriodPayDateCorrectionService.call(pay_period: run.reload, new_pay_date: d(date), reason: "Clerical pay date fix", actor: actor)
  end

  context "with the switch on" do
    before { turn_on_loan_schedules!(company, actor) }

    describe "B1: a scheduled run never also takes its own month as missed" do
      # Mar 15 commits expecting Mar 31; an off-grid Mar 2 run is then
      # answered as March's scheduled payday, so today's calendar makes both
      # claim March.
      def off_grid_march_run(employee)
        commit_run!(calculate_run!(semimonthly("2026-03-15"), [ employee ]), actor)
        off_grid = calculate_run!(regular_run!(company, "2026-02-16", "2026-03-01", "2026-03-02"), [ employee ])
        decide!(off_grid, actor, "scheduled_payday")
        off_grid
      end

      it "targets March once and commits one March due" do
        employee = sample_employee!(company, "Blake")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        off_grid = calculate_run!(off_grid_march_run(employee), [ employee ])

        expect(schedule_line(off_grid, loan)).to have_attributes(slot_status: "scheduled", blocked_reason: nil, missed: [],
          scheduled_amount: 100, missed_amount: 0, target: 100)
        expect { decide!(off_grid, actor, "take_missed_month", covers: [ { employee_loan_id: loan.id, month: "2026-03-01" } ]) }
          .to raise_error(LoanSchedules::Decisions::Invalid, /no missed March installment/)

        commit_run!(off_grid, actor)
        expect(dues(loan)).to eq([ [ "2026-03-01", 100 ] ])
        expect(owed(loan)).to eq(0)
      end

      it "keeps the carry math right when February carried $100" do
        employee = sample_employee!(company, "Casey")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        commit_run!(calculate_run!(semimonthly("2026-02-15"), [ employee ]), actor)
        commit_run!(calculate_run!(semimonthly("2026-02-28"), [ employee ], named: { employee => { loan => 0 } }), actor)
        expect(owed(loan)).to eq(100)

        off_grid = calculate_run!(off_grid_march_run(employee), [ employee ])
        expect(schedule_line(off_grid, loan)).to have_attributes(slot_status: "scheduled", missed: [], scheduled_amount: 100,
          carried_in: 100, target: 200, taken: 200)

        commit_run!(off_grid, actor)
        expect(dues(loan)).to eq([ [ "2026-02-01", 100 ], [ "2026-03-01", 100 ] ])
        expect(owed(loan)).to eq(0)
        expect(loan.reload.current_balance).to eq(800)
      end

      it "refuses a second due for one loan and month within one commit, instead of taking it as a retry" do
        employee = sample_employee!(company, "Devon")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        run = regular_run!(company, "2026-02-16", "2026-03-01", "2026-03-02")
        line = Struct.new(:employee_loan_id, :slot_status, :scheduled_amount, :slot_month, :missed, keyword_init: true)
        own = line.new(employee_loan_id: loan.id, slot_status: "scheduled", scheduled_amount: 100.to_d, slot_month: d("2026-03-01"),
          missed: [ { "month" => "2026-03-01", "slot_pay_date" => "2026-03-15", "amount" => "100.00", "covered" => true } ])
        effects = LoanSchedules::CommitEffects.new(run)

        expect { effects.send(:write_dues!, { 1 => { loan.id => own } }) }
          .to raise_error(LoanSchedules::CommitEffects::Changed, /March 2026's scheduled installment is on this payroll twice/)

        other_loan = legacy_scheduled_loan!(employee, actor: actor, name: "Van loan")
        same = line.new(employee_loan_id: other_loan.id, slot_status: "scheduled", scheduled_amount: 100.to_d,
          slot_month: d("2026-03-01"), missed: [])
        expect { LoanSchedules::CommitEffects.new(run).send(:write_dues!, { 2 => { other_loan.id => same }, 3 => { other_loan.id => same } }) }
          .to raise_error(LoanSchedules::CommitEffects::Changed, /on this payroll twice/)
      end
    end

    describe "B2: already recorded counts only loans with a line on this run" do
      it "refuses 'no scheduled installment' when only a paid-off loan has the month's due" do
        paid = sample_employee!(company, "Ellis")
        starting = sample_employee!(company, "Finley")
        paid_loan = legacy_scheduled_loan!(paid, actor: actor, name: "Loan A", balance: 100)
        later_loan = legacy_scheduled_loan!(starting, actor: actor, name: "Loan B", first_deduction_date: d("2026-11-20"))

        month_end = regular_run!(company, "2026-11-16", "2026-11-30", "2026-12-01")
        commit_run!(calculate_run!(semimonthly("2026-11-15"), [ paid, starting ]), actor)
        expect(paid_loan.reload.status).to eq("paid_off")
        expect(dues(paid_loan)).to eq([ [ "2026-11-01", 100 ] ])

        month_end.update!(pay_date: d("2026-11-30"))
        month_end = calculate_run!(month_end, [ paid, starting ])
        expect(schedule_line(month_end, later_loan).slot_status).to eq("scheduled")
        expect(LoanSchedules::RunContext.new(month_end.reload).already_recorded_on_run?).to be(false)
        expect { decide!(month_end, actor, "not_scheduled_payday") }
          .to raise_error(LoanSchedules::Decisions::Invalid, /doesn't need an answer/)

        commit_run!(month_end, actor)
        expect(dues(later_loan)).to eq([ [ "2026-11-01", 100 ] ])
      end
    end

    describe "B3: a correction of a correction stands in for the root run" do
      it "keeps the chained correction in November's calendar, so November isn't skipped" do
        employee = sample_employee!(company, "Gray")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        nov15 = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        first = commit_run!(calculate_run!(reopen_unpaid!(nov15, "First correction"), [ employee ]), actor)
        second = commit_run!(calculate_run!(reopen_unpaid!(first, "Second correction"), [ employee ]), actor)

        expect(second.source_pay_period_id).to eq(first.id)
        expect(LoanSchedules::MonthPaydays.stand_in_run?(second)).to be(true)
        expect(LoanSchedules::CorrectionChain.root(second)).to eq(nov15)

        dec1 = calculate_run!(regular_run!(company, "2026-11-16", "2026-11-30", "2026-12-01"), [ employee ])
        line = schedule_line(dec1, loan)
        expect(line).to have_attributes(slot_status: "blocked", blocked_reason: "missed_month")
        expect(line.missed).to contain_exactly(include("month" => "2026-11-01", "slot_pay_date" => "2026-11-15", "covered" => false))
      end

      it "shows the correction notice when the root run's scheduled deductions were reversed" do
        employee = sample_employee!(company, "Harper")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
        expect(loan_row(nov30, employee, loan)).to eq(100)

        first = commit_run!(calculate_run!(reopen_unpaid!(nov30, "First correction"), [ employee ]), actor)
        second = reopen_unpaid!(first, "Second correction")
        expect(LoanSchedules::RunBoard.new(second).payload[:correction_notice])
          .to start_with("The payroll this corrects took scheduled loan deductions.")
      end

      it "stops at a repeated run and at another company's run" do
        first = semimonthly("2026-11-15")
        second = semimonthly("2026-11-30")
        first.update_columns(correction_status: "correction", source_pay_period_id: second.id)
        second.update_columns(correction_status: "correction", source_pay_period_id: first.id)
        expect(LoanSchedules::CorrectionChain.roots(company.id)).to eq({})
        expect(LoanSchedules::CorrectionChain.ancestor_ids(first)).to eq([ second.id ])
        expect(LoanSchedules::MonthPaydays.stand_in_run?(first.reload)).to be(false)

        other_company, = loan_schedule_company!
        foreign = semimonthly("2026-10-15", co: other_company)
        orphan = semimonthly("2026-10-31")
        orphan.update_columns(correction_status: "correction", source_pay_period_id: foreign.id)
        expect(LoanSchedules::CorrectionChain.root(orphan.reload)).to be_nil
        expect(LoanSchedules::CorrectionChain.ancestor_ids(orphan)).to eq([])
      end
    end

    describe "B4: committed pay-date moves" do
      it "refuses to move a run with scheduled-loan lines into another month" do
        employee = sample_employee!(company, "Indy")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        nov15 = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        expect(schedule_line(nov15, loan).slot_status).to eq("not_scheduled")

        expect { move_pay_date!(nov15, "2026-12-01") }
          .to raise_error(PayPeriodPayDateCorrectionService::Error, /scheduled loan lines for November.*Void and redo it/)
        expect(nov15.reload.pay_date).to eq(d("2026-11-15"))
      end

      it "refuses the October to November move that would leave November skipped" do
        employee = sample_employee!(company, "Jules")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        oct15 = commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
        expect { move_pay_date!(oct15, "2026-11-01") }.to raise_error(PayPeriodPayDateCorrectionService::Error, /Void and redo it/)

        commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ]), actor)
        expect(dues(loan)).to eq([ [ "2026-10-01", 100 ] ])
      end

      it "counts a correction run standing in for a voided payday when it checks the months" do
        employee = sample_employee!(company, "Kai")
        other = sample_employee!(company, "Lane")
        legacy_scheduled_loan!(employee, actor: actor)
        oct15 = commit_run!(calculate_run!(semimonthly("2026-10-15"), [ other ]), actor)
        nov15 = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        void_run!(nov15, actor)
        stand_in = PayPeriodCorrectionService.create_correction_run!(source_pay_period: nov15, actor: actor, reason: "Redo Nov 15")
        commit_run!(calculate_run!(stand_in, [ employee ]), actor)
        expect(LoanSchedules::MonthPaydays.calendar(stand_in.reload).status).to eq("not_scheduled")

        # Oct 15 moved to Nov 1 would make the Nov 15 stand-in November's
        # scheduled payday after it committed as not scheduled.
        expect { move_pay_date!(oct15, "2026-11-01") }
          .to raise_error(PayPeriodPayDateCorrectionService::Error, /would change which payday is scheduled/)
        expect(oct15.reload.pay_date).to eq(d("2026-10-15"))
      end
    end

    describe "S5: a reversed paycheck is never a missed month" do
      it "bills only the employee whose November paycheck stood" do
        reversed = sample_employee!(company, "Morgan")
        paid = sample_employee!(company, "Noel")
        reversed_loan = legacy_scheduled_loan!(reversed, actor: actor, name: "Loan A")
        paid_loan = legacy_scheduled_loan!(paid, actor: actor, name: "Loan B")
        nov15 = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ reversed, paid ]), actor)
        item = PayrollItem.find_by!(pay_period_id: nov15.id, employee_id: reversed.id)
        ReversePaycheckService.call(payroll_item: item, actor: actor, reason: "Paid by mistake on Nov 15")
        expect(item.reload.payroll_reversed_at).to be_present

        dec1 = calculate_run!(regular_run!(company, "2026-11-16", "2026-11-30", "2026-12-01"), [ reversed, paid ])
        expect(schedule_line(dec1, reversed_loan)).to have_attributes(slot_status: "not_scheduled", blocked_reason: nil, missed: [])
        expect(schedule_line(dec1, paid_loan)).to have_attributes(slot_status: "blocked", blocked_reason: "missed_month")
      end
    end

    describe "S6: the later-month card names the run that blocks" do
      it "skips a voided later run" do
        employee = sample_employee!(company, "Oakley")
        legacy_scheduled_loan!(employee, actor: actor)
        commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
        oct31 = calculate_run!(semimonthly("2026-10-31"), [ employee ])
        commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        void_run!(commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor), actor)
        commit_run!(calculate_run!(semimonthly("2026-12-15"), [ employee ]), actor)
        dec31 = commit_run!(calculate_run!(semimonthly("2026-12-31"), [ employee ]), actor)

        card = LoanSchedules::RunBoard.new(calculate_run!(oct31, [ employee ])).payload[:cards]
          .find { |candidate| candidate[:type] == "later_month_recorded" }
        expect(card).to include(recorded_pay_period_id: dec31.id, recorded_pay_date: "2026-12-31")
        expect(card[:message]).to start_with("December's scheduled loan deduction was already recorded on the Dec 31 payroll.")
      end
    end

    describe "S7: a carried amount on a loan that can't deduct" do
      it "warns when the loan's payroll field ended" do
        employee = sample_employee!(company, "Parker")
        field = create(:payroll_field_definition, company: company, name: "Field loan", kind: "deduction", category: "loan",
          tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 100, show_in_payroll_grid: true)
        loan = EmployeeLoan.create!(employee: employee, company: company, name: "Field loan", original_amount: 500,
          current_balance: 500, opening_balance: 500, balance_as_of: d("2026-01-01"), payment_amount: 100,
          first_deduction_date: d("2026-01-01"), status: "active", created_by: actor,
          deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
        assignment = EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan,
          amount: 100, active: true)
        commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
        commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
        expect(owed(loan)).to eq(100)

        assignment.update!(end_date: PayrollBusinessClock.today - 1)
        expect(LoanSchedules::LoanSettings.detail(loan.reload)[:warnings]).to contain_exactly(
          code: "carried_not_eligible",
          message: "Field loan has $100.00 carried. It isn't collected while the loan has no active payroll deduction. " \
            "Restart its deduction, or waive the carried amount."
        )
      end
    end

    describe "a due waived after its run committed (PR 1's open question)" do
      it "leaves the committed run's lines as saved and never carries the waiver as a negative amount" do
        employee = sample_employee!(company, "Quinn")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
        commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
        commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ], named: { employee => { loan => 0 } }), actor)
        expect(schedule_line(nov30, loan)).to have_attributes(scheduled_amount: 100, carried_in: 100, target: 200, taken: 0)
        expect(owed(loan)).to eq(200)

        LoanSchedules::Waiver.call(loan: loan.reload, actor: actor, reason: "Forgiven by the owner", amount: 200)
        expect(owed(loan)).to eq(0)

        # Left out, Nov 30's own due no longer absorbs the waiver: the view
        # stops at zero instead of carrying -$100.
        expect(LoanSchedules::Ledger.owed(loan, excluding_pay_period_id: nov30.id)).to eq(0)
        expect(LoanSchedules::Ledger.carried_from(loan, excluding_pay_period_id: nov30.id)).to eq([])

        row = LoanSchedules::RunBoard.new(nov30.reload).payload[:lines].sole
        expect(row).to include(carried_in: "100.00", target: "200.00", taken: "0.00", stale: false)

        commit_run!(calculate_run!(semimonthly("2026-12-15"), [ employee ]), actor)
        dec31 = commit_run!(calculate_run!(semimonthly("2026-12-31"), [ employee ]), actor)
        expect(schedule_line(dec31, loan)).to have_attributes(scheduled_amount: 100, carried_in: 0, target: 100, taken: 100)
        expect(owed(loan)).to eq(0)
      end
    end

    describe "PR 1: a payment entry never exceeds its loan payment" do
      it "holds for payroll, manual and paid-off payments" do
        employee = sample_employee!(company, "Rowan")
        loan = legacy_scheduled_loan!(employee, actor: actor, balance: 400)
        commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
        commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
        commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ], named: { employee => { loan => 150 } }), actor)
        expect(owed(loan)).to eq(50)

        loan.reload.record_payment!(amount: 30, recorded_by: actor, notes: "Cash toward the carry")
        commit_run!(calculate_run!(semimonthly("2026-12-15"), [ employee ]), actor)
        commit_run!(calculate_run!(semimonthly("2026-12-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
        loan.reload.mark_paid_off!(recorded_by: actor, notes: "Paid in full")

        payments = EmployeeLoanScheduleEntry.where(employee_loan_id: loan.id, entry_type: "payment").includes(:loan_transaction).to_a
        expect(payments.size).to eq(3)
        expect(payments).to all(satisfy { |entry| entry.amount <= entry.loan_transaction.amount })
        expect(owed(loan)).to eq(0)
      end
    end

    describe "N9: commit turns a schedule ArgumentError into a refusal" do
      it "raises InvalidTransitionError" do
        employee = sample_employee!(company, "Reese")
        legacy_scheduled_loan!(employee, actor: actor)
        run = approve_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        allow_any_instance_of(LoanSchedules::CommitEffects).to receive(:apply!).and_raise(ArgumentError, "Truck loan: line is gone")

        expect { PayPeriodLifecycleService.new(pay_period: run.reload, actor: actor).commit! }
          .to raise_error(PayPeriodLifecycleService::InvalidTransitionError, "Truck loan: line is gone")
        expect(run.reload.status).to eq("approved")
      end
    end

    describe "N10: next scheduled payday" do
      it "starts at the loan's first deduction date and builds each year's calendar once" do
        employee = sample_employee!(company, "Sage")
        loan = legacy_scheduled_loan!(employee, actor: actor, first_deduction_date: d("2026-12-20"))
        nov15 = semimonthly("2026-11-15")
        calendars = {}
        allow(PaydayRule).to receive(:year_calendar).and_call_original

        expect(LoanSchedules::NextPayday.for(loan, after: nov15, calendars: calendars)).to eq(d("2026-12-31"))
        expect(LoanSchedules::NextPayday.for(loan, after: nov15, calendars: calendars)).to eq(d("2026-12-31"))
        # Built once across both calls; December answers, so 2027 is never needed.
        expect(PaydayRule).to have_received(:year_calendar).once
        expect(LoanSchedules::NextPayday.for(loan.tap { |l| l.first_deduction_date = d("2026-01-01") }, after: nov15)).to eq(d("2026-11-30"))
      end
    end

    describe "approval freeze (PR 1)" do
      it "names the unapprove step instead of the trigger error" do
        employee = sample_employee!(company, "Tatum")
        legacy_scheduled_loan!(employee, actor: actor)
        run = approve_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        item = PayrollItem.find_by!(pay_period_id: run.id, employee_id: employee.id)

        expect { item.reload.calculate! }.to raise_error(/Unapprove this payroll before recalculating it/)
      end
    end
  end

  describe "N8: with the switch off the board shows only why a scheduled loan can't calculate" do
    it "has no calendar cards" do
      employee = sample_employee!(company, "Uma")
      legacy_scheduled_loan!(employee, actor: actor)
      off_grid = regular_run!(company, "2026-02-16", "2026-03-01", "2026-03-02")
      create(:payroll_item, pay_period: off_grid, employee: employee, company: company)
      expect(LoanSchedules::MonthPaydays.calendar(off_grid).status).to eq("needs_review")

      payload = LoanSchedules::RunBoard.new(off_grid).payload
      expect(payload[:enabled]).to be(false)
      expect(payload[:cards].map { |card| card[:type] }).to eq([ "calculation_error" ])
      expect(payload[:cards].sole[:message]).to include("scheduled loan deductions are off for this client")
    end
  end
end
