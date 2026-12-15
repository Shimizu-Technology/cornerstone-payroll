# frozen_string_literal: true

require "rails_helper"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §9 multi-month sequences and §12
# PR 2 acceptance: real calculation, approve, commit, void and correction
# runs on synthetic semimonthly and biweekly companies. 2026 pay dates: the
# 2027 withholding rules aren't in the app yet, so 2027 dates are covered by
# the calendar specs (month_paydays_spec.rb).
RSpec.describe "Scheduled loan deductions across months" do
  before { ensure_verified_test_tax_years(2026) }

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:actor) { setup.last }

  before { turn_on_loan_schedules!(company, actor) }

  def semimonthly(pay)
    pay = Date.iso8601(pay)
    if pay.day == 15
      regular_run!(company, pay.change(day: 1).iso8601, pay.iso8601, pay.iso8601)
    else
      regular_run!(company, pay.change(day: 16).iso8601, pay.end_of_month.iso8601, pay.iso8601)
    end
  end

  describe "the normal semimonthly case, Nov–Dec 2026" do
    it "deducts once a month on the second payday, beside an unchanged every-payday loan (sequences 4 and 14)" do
      employee = sample_employee!(company, "Avery")
      loan = legacy_scheduled_loan!(employee, actor: actor)
      control = legacy_scheduled_loan!(employee, actor: actor, name: "Tool loan", amount: 25, balance: 500,
        schedule: LoanSchedules::EVERY_PAYDAY)

      nov15 = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      expect(loan_row(nov15, employee, loan)).to eq(0)
      expect(loan_row(nov15, employee, control)).to eq(25)
      expect(schedule_line(nov15, loan)).to have_attributes(slot_status: "not_scheduled", target: 0, taken: 0)

      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      expect(loan_row(nov30, employee, loan)).to eq(100)
      expect(schedule_line(nov30, loan)).to have_attributes(slot_status: "scheduled", payday_position: 2, scheduled_amount: 100,
        carried_in: 0, target: 100, taken: 100)
      expect(loan.reload.current_balance).to eq(900)

      dec15 = commit_run!(calculate_run!(semimonthly("2026-12-15"), [ employee ]), actor)
      dec31 = commit_run!(calculate_run!(semimonthly("2026-12-31"), [ employee ]), actor)
      expect(loan_row(dec15, employee, loan)).to eq(0)
      expect(loan_row(dec31, employee, loan)).to eq(100)
      expect(dues(loan)).to eq([ [ "2026-11-01", 100 ], [ "2026-12-01", 100 ] ])
      expect(owed(loan)).to eq(0)
      expect(control.reload.current_balance).to eq(400)
      expect(control.schedule_entries).to be_empty
      expect(PayrollItemLoanScheduleLine.where(employee_loan_id: control.id)).to be_empty
    end
  end

  describe "carry-forward" do
    let(:employee) { sample_employee!(company, "Blake") }
    let(:loan) { legacy_scheduled_loan!(employee, actor: actor) }

    before do
      loan
      commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
    end

    it "takes a skipped month on the next scheduled payday (sequence 1)" do
      oct31 = commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
      expect(schedule_line(oct31, loan)).to have_attributes(slot_status: "scheduled", target: 100, requested: 0, taken: 0)
      expect(owed(loan)).to eq(100)

      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      expect(loan_row(nov30, employee, loan)).to eq(200)
      expect(schedule_line(nov30, loan)).to have_attributes(scheduled_amount: 100, carried_in: 100, target: 200,
        carried_from: [ { "pay_date" => "2026-10-31", "amount" => "100.00" } ])
      expect(owed(loan)).to eq(0)
      expect(loan.reload.current_balance).to eq(800)
    end

    it "carries what the net-pay floor cut and takes it next month, never touching a garnishment (sequence 2, B6)" do
      garnish = DeductionType.create!(company: company, name: "Wage garnishment", category: "post_tax", sub_category: "garnishment", active: true)
      EmployeeDeduction.create!(employee: employee, deduction_type: garnish, amount: 60, is_percentage: false, active: true)
      oct31 = commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], hours: { employee => 6 }), actor)
      item = PayrollItem.find_by!(pay_period_id: oct31.id, employee_id: employee.id)
      taken = loan_row(oct31, employee, loan)
      expect(taken).to be < 100
      expect(item.payroll_item_deductions.find_by(deduction_type: garnish).amount).to eq(60)
      expect(item.net_pay).to eq(0)
      expect(schedule_line(oct31, loan)).to have_attributes(target: 100, taken: taken)
      expect(owed(loan)).to eq(100 - taken)

      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      expect(loan_row(nov30, employee, loan)).to eq(200 - taken)
      expect(owed(loan)).to eq(0)
    end

    it "takes the installment plus what is left after a waiver (sequence 3)" do
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
      LoanSchedules::Waiver.call(loan: loan.reload, actor: actor, reason: "Synthetic hardship waiver", amount: 60)
      expect(owed(loan)).to eq(40)
      expect(loan.reload.current_balance).to eq(1_000)

      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      expect(loan_row(nov30, employee, loan)).to eq(140)
    end

    it "blocks a commit after a waiver made since approval, until the run is recalculated (sequence 8)" do
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
      approve_run!(nov30, actor)
      LoanSchedules::Waiver.call(loan: loan.reload, actor: actor, reason: "Synthetic hardship waiver", amount: 60)

      expect { PayPeriodLifecycleService.new(pay_period: nov30.reload, actor: actor).commit! }
        .to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Truck loan: repayment schedule changed/)
      PayPeriodLifecycleService.new(pay_period: nov30.reload, actor: actor).unapprove!(reason: "Recalculate after the waiver")
      commit_run!(calculate_run!(nov30, [ employee ]), actor)
      expect(loan_row(nov30, employee, loan)).to eq(140)
      expect(owed(loan)).to eq(0)
    end

    it "caps the last installment at the balance and carries nothing after payoff, mid catch-up (sequence 9)" do
      small = legacy_scheduled_loan!(employee, actor: actor, name: "Phone loan", amount: 100, balance: 150)
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0, small => 0 } }), actor)
      expect(owed(small)).to eq(100)

      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      expect(schedule_line(nov30, small)).to have_attributes(scheduled_amount: 50, carried_in: 100, target: 150, balance_capped: true)
      expect(loan_row(nov30, employee, small)).to eq(150)
      expect(small.reload).to have_attributes(current_balance: 0, status: "paid_off")
      expect(owed(small)).to eq(0)
      expect(dues(small)).to eq([ [ "2026-10-01", 100 ], [ "2026-11-01", 50 ] ])

      void_run!(nov30, actor)
      expect(small.reload).to have_attributes(current_balance: 150, status: "active")
      expect(owed(small)).to eq(150)
    end
  end

  describe "off-cycle and correction runs (decision 4)" do
    let(:employee) { sample_employee!(company, "Casey") }
    let(:loan) { legacy_scheduled_loan!(employee, actor: actor) }

    before do
      loan
      commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), actor)
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 30 } }), actor)
      expect(owed(loan)).to eq(70)
    end

    def bonus_run
      regular_run!(company, "2026-11-01", "2026-11-06", "2026-11-06", run_purpose: "bonus", includes_recurring_items: false,
        includes_base_salary: false)
    end

    it "takes nothing on a bonus run without an override (sequence 6)" do
      bonus = commit_run!(calculate_run!(bonus_run, [ employee ]), actor)
      expect(loan_row(bonus, employee, loan)).to eq(0)
      expect(schedule_line(bonus, loan)).to have_attributes(slot_status: "not_scheduled", target: 0)
      expect(owed(loan)).to eq(70)
    end

    it "collects only the carry with the override, then the next scheduled payday takes just the installment (sequence 6)" do
      bonus = bonus_run
      decide!(bonus, actor, "collect_carried_on_run")
      bonus = commit_run!(calculate_run!(bonus, [ employee ]), actor)
      expect(loan_row(bonus, employee, loan)).to eq(70)
      expect(schedule_line(bonus, loan)).to have_attributes(slot_status: "collect_only", slot_basis: "run_override",
        carried_in: 70, target: 70, scheduled_amount: 0)
      expect(owed(loan)).to eq(0)
      expect(dues(loan)).to eq([ [ "2026-10-01", 100 ] ])

      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      expect(loan_row(nov30, employee, loan)).to eq(100)
    end

    it "lets the worksheet lower the collected amount, and still calculates beside a direct loan amount (R2-S3)" do
      bonus = bonus_run
      decide!(bonus, actor, "collect_carried_on_run")
      bonus = commit_run!(calculate_run!(bonus, [ employee ], named: { employee => { loan => 20 } }, loan_deduction: { employee => 15 }), actor)
      expect(loan_row(bonus, employee, loan)).to eq(20)
      expect(owed(loan)).to eq(50)
    end
  end

  describe "void, unapprove and recalculate (sequences 7 and 10)" do
    let(:employee) { sample_employee!(company, "Devon") }
    let(:loan) { legacy_scheduled_loan!(employee, actor: actor) }

    before do
      loan
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
    end

    it "puts the payment back on the books as owed, with no second due, and the correction run takes nothing without a decision" do
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      void_run!(nov30, actor)
      expect(owed(loan)).to eq(100)
      expect(loan.reload.current_balance).to eq(1_000)
      expect(EmployeeLoanScheduleEntry.where(employee_loan_id: loan.id).pluck(:entry_type)).to eq(%w[due payment payment_reversal])

      correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: nov30, actor: actor, reason: "Synthetic redo")
      correction = commit_run!(calculate_run!(correction, [ employee ]), actor)
      expect(loan_row(correction, employee, loan)).to eq(0)
      expect(owed(loan)).to eq(100)
      expect(dues(loan)).to eq([ [ "2026-11-01", 100 ] ])

      dec15 = commit_run!(calculate_run!(semimonthly("2026-12-15"), [ employee ]), actor)
      expect(loan_row(dec15, employee, loan)).to eq(0)
      dec31 = commit_run!(calculate_run!(semimonthly("2026-12-31"), [ employee ]), actor)
      expect(loan_row(dec31, employee, loan)).to eq(200)
      expect(owed(loan)).to eq(0)
    end

    it "collects the carry on the correction run with a decision" do
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
      void_run!(nov30, actor)
      correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: nov30, actor: actor, reason: "Synthetic redo")
      decide!(correction, actor, "collect_carried_on_run")
      correction = commit_run!(calculate_run!(correction, [ employee ]), actor)
      expect(loan_row(correction, employee, loan)).to eq(100)
      expect(owed(loan)).to eq(0)
      expect(dues(loan)).to eq([ [ "2026-11-01", 100 ] ])
    end

    it "resets copied overrides on an unpaid reopen of the scheduled payday (sequence 10, S2)" do
      nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ], named: { employee => { loan => 40 } }), actor)
      expect(owed(loan)).to eq(60)
      correction = PayPeriodCorrectionService.reopen_unpaid!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: nov30.reload, actor: actor, reason: "Synthetic reopen")
      copied = correction.payroll_items.find_by!(employee_id: employee.id)
      expect(copied.named_loan_payments).to eq({})
      expect(owed(loan)).to eq(100)
    end

    it "rebuilds lines after an unapprove and recalculation" do
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ], named: { employee => { loan => 40 } })
      approve_run!(nov30, actor)
      PayPeriodLifecycleService.new(pay_period: nov30.reload, actor: actor).unapprove!(reason: "Take the full amount")
      commit_run!(calculate_run!(nov30, [ employee ]), actor)
      expect(schedule_line(nov30, loan)).to have_attributes(taken: 100, requested: nil)
      expect(owed(loan)).to eq(0)
    end
  end

  describe "a month-end payroll dated the next month, and the never-skip rule (sequence 11, R2-B3)" do
    let(:missed) { sample_employee!(company, "Ellis") }
    let(:late_start) { sample_employee!(company, "Finley") }
    let(:absent) { sample_employee!(company, "Gray") }
    let(:switched) { sample_employee!(company, "Harper") }
    let!(:missed_loan) { legacy_scheduled_loan!(missed, actor: actor) }
    let!(:late_loan) { legacy_scheduled_loan!(late_start, actor: actor, first_deduction_date: Date.new(2026, 12, 1)) }
    let!(:absent_loan) { legacy_scheduled_loan!(absent, actor: actor) }
    let!(:switched_loan) { legacy_scheduled_loan!(switched, actor: actor, schedule: LoanSchedules::EVERY_PAYDAY) }

    before do
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ missed, late_start, absent, switched ]), actor)
      # Nov 15 is committed expecting a Nov 30 payday; the employee who is
      # absent isn't on it.
      nov15 = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ missed, late_start, switched ]), actor)
      expect(schedule_line(nov15, missed_loan).slot_status).to eq("not_scheduled")
      expect(loan_row(nov15, switched, switched_loan)).to eq(100)
      LoanSchedules.with_open_switch!(company) { switched_loan.reload.update!(deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH) }
    end

    def dec1_run
      regular_run!(company, "2026-11-16", "2026-11-30", "2026-12-01")
    end

    it "blocks only the missed loan until November's installment is taken, then charges each month once" do
      dec1 = calculate_run!(dec1_run, [ missed, late_start, absent, switched ])
      expect(schedule_line(dec1, missed_loan)).to have_attributes(slot_status: "blocked", blocked_reason: "missed_month", target: 0)
      [ late_loan, absent_loan, switched_loan ].each do |other|
        expect(schedule_line(dec1, other)).to have_attributes(slot_status: "not_scheduled", missed: [])
      end
      board = LoanSchedules::RunBoard.new(dec1).payload
      card = board[:cards].find { |candidate| candidate[:type] == "missed_month" }
      expect(card).to include(month: "2026-11-01", slot_pay_date: "2026-11-15", blocking: true,
        covers: [ { employee_loan_id: missed_loan.id, month: "2026-11-01" } ])
      expect(card[:message]).to eq("November's scheduled payday was Nov 15, and November's loan installment wasn't taken for " \
        "this employee: Ellis Sample (Truck loan $100.00).")
      expect { approve_run!(dec1, actor) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /November's scheduled payday was Nov 15/)

      decide!(dec1, actor, "take_missed_month", covers: card[:covers])
      dec1 = commit_run!(calculate_run!(dec1, [ missed, late_start, absent, switched ]), actor)
      expect(schedule_line(dec1, missed_loan)).to have_attributes(slot_status: "not_scheduled", missed_amount: 100, target: 100, taken: 100)
      expect(loan_row(dec1, missed, missed_loan)).to eq(100)
      expect(dues(missed_loan)).to eq([ [ "2026-10-01", 100 ], [ "2026-11-01", 100 ] ])
      expect(EmployeeLoanScheduleEntry.find_by(employee_loan_id: missed_loan.id, due_month: Date.new(2026, 11, 1)).slot_pay_date)
        .to eq(Date.new(2026, 11, 15))
      [ late_loan, absent_loan, switched_loan ].each { |other| expect(loan_row(dec1, other.employee, other)).to eq(0) }

      dec15 = commit_run!(calculate_run!(semimonthly("2026-12-15"), [ missed, late_start, absent, switched ]), actor)
      [ missed_loan, late_loan, absent_loan, switched_loan ].each { |each_loan| expect(loan_row(dec15, each_loan.employee, each_loan)).to eq(100) }
      dec31 = commit_run!(calculate_run!(semimonthly("2026-12-31"), [ missed, late_start, absent, switched ]), actor)
      [ missed_loan, late_loan, absent_loan, switched_loan ].each { |each_loan| expect(loan_row(dec31, each_loan.employee, each_loan)).to eq(0) }
      expect(dues(missed_loan).map(&:first)).to eq(%w[2026-10-01 2026-11-01 2026-12-01])
      expect(dues(absent_loan).map(&:first)).to eq(%w[2026-10-01 2026-12-01])
      expect(dues(late_loan).map(&:first)).to eq(%w[2026-12-01])
    end

    it "finds November on Dec 15 when Dec 15 is committed before Dec 1, without a later-month deadlock" do
      dec1 = calculate_run!(dec1_run, [ missed, late_start, absent, switched ])
      dec15 = calculate_run!(semimonthly("2026-12-15"), [ missed ])
      expect(schedule_line(dec15, missed_loan)).to have_attributes(slot_status: "blocked", blocked_reason: "missed_month")
      decide!(dec15, actor, "take_missed_month", covers: [ { employee_loan_id: missed_loan.id, month: "2026-11-01" } ])
      dec15 = commit_run!(calculate_run!(dec15, [ missed ]), actor)
      expect(loan_row(dec15, missed, missed_loan)).to eq(200)
      expect(dues(missed_loan).map(&:first)).to eq(%w[2026-10-01 2026-11-01 2026-12-01])

      dec1 = commit_run!(calculate_run!(dec1, [ missed, late_start, absent, switched ]), actor)
      expect(schedule_line(dec1, missed_loan)).to have_attributes(slot_status: "not_scheduled", missed: [], target: 0)
    end

    it "catches the missed month on the next run an absent employee is on" do
      dec1 = calculate_run!(dec1_run, [ late_start, absent ])
      expect(PayrollItemLoanScheduleLine.where(pay_period_id: dec1.id, employee_loan_id: missed_loan.id)).to be_empty
      commit_run!(dec1, actor)
      dec15 = calculate_run!(semimonthly("2026-12-15"), [ missed ])
      expect(schedule_line(dec15, missed_loan)).to have_attributes(slot_status: "blocked", blocked_reason: "missed_month")
    end
  end

  describe "an already recorded month and a later month recorded first" do
    let(:employee) { sample_employee!(company, "Indy") }
    let(:loan) { legacy_scheduled_loan!(employee, actor: actor) }

    it "blocks a second scheduled payday for a month until staff say it takes no installment" do
      loan
      # The month-end payroll is first dated Dec 1, so Nov 15 is November's
      # only payday and records November's installment.
      month_end = regular_run!(company, "2026-11-16", "2026-11-30", "2026-12-01")
      nov15 = commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      expect(loan_row(nov15, employee, loan)).to eq(100)
      # Staff then pay the month-end payroll on Nov 30 after all.
      month_end.update!(pay_date: Date.new(2026, 11, 30))
      month_end = calculate_run!(month_end, [ employee ])
      expect(schedule_line(month_end, loan)).to have_attributes(slot_status: "blocked", blocked_reason: "already_recorded", target: 0)
      card = LoanSchedules::RunBoard.new(month_end).payload[:cards].find { |candidate| candidate[:type] == "already_recorded" }
      expect(card[:message]).to eq("November's scheduled loan deduction was already recorded on the Nov 15 payroll. " \
        "This payroll would also be November's scheduled payday.")

      decide!(month_end, actor, "not_scheduled_payday")
      month_end = commit_run!(calculate_run!(month_end, [ employee ]), actor)
      expect(schedule_line(month_end, loan)).to have_attributes(slot_status: "not_scheduled", slot_basis: "staff_decision")
      expect(loan_row(month_end, employee, loan)).to eq(0)
      expect(dues(loan)).to eq([ [ "2026-11-01", 100 ] ])
    end

    it "refuses a month's scheduled payday after a later month was committed" do
      loan
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
      commit_run!(calculate_run!(semimonthly("2026-12-15"), [ employee ]), actor)
      commit_run!(calculate_run!(semimonthly("2026-12-31"), [ employee ]), actor)
      nov30 = calculate_run!(nov30, [ employee ])
      expect(schedule_line(nov30, loan)).to have_attributes(slot_status: "blocked", blocked_reason: "later_month_recorded")
      expect { approve_run!(nov30, actor) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /pay-date order/)
    end
  end

  describe "a biweekly company (sequences 4 and 5 on Friday paydays)" do
    let(:setup) { loan_schedule_company!(frequency: :biweekly) }

    it "deducts only on the second of three paydays in May 2026" do
      employee = sample_employee!(company, "Jules")
      loan = legacy_scheduled_loan!(employee, actor: actor)
      may1 = commit_run!(calculate_run!(regular_run!(company, "2026-04-18", "2026-05-01", "2026-05-01"), [ employee ]), actor)
      may15 = commit_run!(calculate_run!(regular_run!(company, "2026-05-02", "2026-05-15", "2026-05-15"), [ employee ]), actor)
      may29 = commit_run!(calculate_run!(regular_run!(company, "2026-05-16", "2026-05-29", "2026-05-29"), [ employee ]), actor)
      expect([ may1, may15, may29 ].map { |run| loan_row(run, employee, loan) }).to eq([ 0, 100, 0 ])
      expect(schedule_line(may15, loan).payday_position).to eq(2)
      jun12 = commit_run!(calculate_run!(regular_run!(company, "2026-05-30", "2026-06-12", "2026-06-12"), [ employee ],
        named: { employee => {} }), actor)
      jun26 = commit_run!(calculate_run!(regular_run!(company, "2026-06-13", "2026-06-26", "2026-06-26"), [ employee ],
        named: { employee => { loan => 0 } }), actor)
      expect([ jun12, jun26 ].map { |run| loan_row(run, employee, loan) }).to eq([ 0, 0 ])
      expect(owed(loan)).to eq(100)
      jul10 = commit_run!(calculate_run!(regular_run!(company, "2026-06-27", "2026-07-10", "2026-07-10"), [ employee ]), actor)
      jul24 = commit_run!(calculate_run!(regular_run!(company, "2026-07-11", "2026-07-24", "2026-07-24"), [ employee ]), actor)
      expect([ jul10, jul24 ].map { |run| loan_row(run, employee, loan) }).to eq([ 0, 200 ])
    end
  end

  describe "switching off (sequence 13)" do
    it "refuses to turn off while a loan is on the second payday" do
      employee = sample_employee!(company, "Kai")
      legacy_scheduled_loan!(employee, actor: actor)
      activation = CompanyModuleSwitch.open.find_by!(company: company, key: LoanSchedules::SCHEDULE_KEY)
      expect do
        ModuleSwitch.turn_off!(company, LoanSchedules::SCHEDULE_KEY, actor: actor, expected_id: activation.id, reason: "Synthetic turn off")
      end.to raise_error(ModuleSwitch::Invalid, /still on the second payday of the month/)
    end
  end
end
