# frozen_string_literal: true

require "rails_helper"

# Regressions from CodeRabbit's full review of PR 2 (#1128 at 0e347b1c8):
# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §4.2, §4.3, §5.3, §5.5, §6.3,
# §6.4. Each scenario failed before its fix. Synthetic companies only.
RSpec.describe "Scheduled loan review regressions, round 3" do
  before { ensure_verified_test_tax_years(2026) }

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:actor) { setup.last }

  def d(value) = Date.iso8601(value)

  def semimonthly(pay)
    pay = d(pay)
    start = pay.day == 15 ? pay.change(day: 1) : pay.change(day: 16)
    regular_run!(company, start.iso8601, pay.iso8601, pay.iso8601)
  end

  def item_for(run, employee)
    PayrollItem.find_by!(pay_period_id: run.id, employee_id: employee.id)
  end

  def field_loan!(employee, name:, amount: 100, balance: 500)
    field = create(:payroll_field_definition, company: company, name: name, kind: "deduction", category: "loan",
      tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: amount, show_in_payroll_grid: true)
    loan = EmployeeLoan.create!(employee: employee, company: company, name: name, original_amount: balance,
      current_balance: balance, opening_balance: balance, balance_as_of: d("2026-01-01"), payment_amount: amount,
      first_deduction_date: d("2026-01-01"), status: "active", created_by: actor,
      deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH)
    EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan, amount: amount, active: true)
    [ field, loan ]
  end

  context "with the switch on" do
    before { turn_on_loan_schedules!(company, actor) }

    describe "thread 1: a manual payment racing the commit that writes the loan's first due (§6.4)" do
      it "re-checks the ledger under the loan lock and applies the payment to the new carry" do
        employee = sample_employee!(company, "Ivy")
        loan = legacy_scheduled_loan!(employee, actor: actor, balance: 150)
        nov30 = semimonthly("2026-11-30")
        racing = EmployeeLoan.find(loan.id)
        written = false
        # The commit writes the due while this payment waits for the loan lock.
        allow(racing).to receive(:with_lock).and_wrap_original do |original, *args, &block|
          unless written
            written = true
            LoanSchedules::Ledger.append!(EmployeeLoan.find(loan.id), entry_type: "due", amount: 100,
              due_month: d("2026-11-01"), slot_pay_date: d("2026-11-30"), pay_period: nov30)
          end
          original.call(*args, &block)
        end

        expect(racing.record_payment!(amount: 150, recorded_by: actor)).to eq(150)
        expect(loan.reload).to have_attributes(current_balance: 0, status: "paid_off")
        expect(owed(loan)).to eq(0)
        expect(EmployeeLoanScheduleEntry.where(employee_loan_id: loan.id, entry_type: "payment").sum(:amount)).to eq(100)
      end
    end

    describe "thread 2: the schedule setting is compared at approve and commit (§5.5 step 1)" do
      # Oct 31 and Nov 15 are recorded, so a schedule row starting Nov 16
      # leaves Nov 30's calendar answer and amounts unchanged.
      def calculated_nov30
        employee = sample_employee!(company, "Wren")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ]), actor)
        commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        [ calculate_run!(semimonthly("2026-11-30"), [ employee ]), loan ]
      end

      def replace_schedule!(**changes)
        current = CompanyPaySchedule.find_by!(company_id: company.id, ends_on: nil)
        current.update_columns(ends_on: d("2026-11-15"))
        attributes = current.attributes.except("id", "created_at", "updated_at", "ends_on").merge("effective_on" => d("2026-11-16"))
        CompanyPaySchedule.create!(attributes.merge(changes.stringify_keys))
      end

      def stale?(run)
        LoanSchedules::RunBoard.new(run.reload).payload[:lines].first[:stale]
      end

      it "makes the line stale and refuses approval after a pay-date offset change" do
        run, loan = calculated_nov30
        replace_schedule!(pay_date_offset_days: 2)
        expect(LoanSchedules::MonthPaydays.calendar(run.reload)).to have_attributes(status: "scheduled", position: 2)
        expect(LoanSchedules::RunContext.new(run).line_for(loan, payroll_item: run.payroll_items.first).target).to eq(100)
        expect(stale?(run)).to be(true)
        expect { approve_run!(run, actor) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /repayment schedule changed/)
      end

      it "leaves the line current after a deadline-only edit" do
        run, = calculated_nov30
        replace_schedule!(client_files_due_days_before_payday: 9)
        expect(stale?(run)).to be(false)
        expect { commit_run!(run, actor) }.not_to raise_error
      end
    end

    describe "thread 3: an off-grid duplicate is duplicate_period, not an overridable question (§4.2)" do
      it "blocks both runs with no override" do
        employee = sample_employee!(company, "Ash")
        legacy_scheduled_loan!(employee, actor: actor)
        first = regular_run!(company, "2026-11-01", "2026-11-20", "2026-11-20")
        second = regular_run!(company, "2026-11-01", "2026-11-20", "2026-11-21")
        [ first, second ].each do |run|
          expect(LoanSchedules::MonthPaydays.calendar(run)).to have_attributes(status: "duplicate_period", reason: "duplicate_period")
        end
        calculate_run!(first, [ employee ])
        expect { decide!(first, actor, "scheduled_payday") }.to raise_error(LoanSchedules::Decisions::Invalid)
        card = LoanSchedules::RunBoard.new(first.reload).payload[:cards].find { |candidate| candidate[:type] == "duplicate_period" }
        expect(card).to include(blocking: true)
      end
    end

    describe "thread 4: the next scheduled payday uses the schedule in effect for each month" do
      def change_offset!(effective_on, offset)
        current = CompanyPaySchedule.find_by!(company_id: company.id, ends_on: nil)
        current.update_columns(ends_on: d(effective_on) - 1)
        attributes = current.attributes.except("id", "created_at", "updated_at", "ends_on")
        CompanyPaySchedule.create!(attributes.merge("effective_on" => d(effective_on), "pay_date_offset_days" => offset))
      end

      it "omits a month a schedule change makes uncertain and projects later months with the new schedule" do
        employee = sample_employee!(company, "Elm")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        dec31 = semimonthly("2026-12-31")
        change_offset!("2027-01-01", 5)

        expect(LoanSchedules::NextPayday.for(loan, after: dec31)).to be_nil
        loan.first_deduction_date = d("2027-03-01")
        # Feb 28 + 5 and Mar 15 + 5; the December schedule would say Mar 31.
        expect(LoanSchedules::NextPayday.for(loan, after: dec31)).to eq(d("2027-03-20"))
      end
    end

    describe "thread 5: the next scheduled payday counts recorded correction runs" do
      it "follows a correction that moved the Nov 30 period to Dec 1" do
        employee = sample_employee!(company, "Fir")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        nov15 = semimonthly("2026-11-15")
        source = regular_run!(company, "2026-11-16", "2026-11-30", "2026-11-30", status: "committed", committed_at: Time.current,
          correction_status: "voided", voided_at: Time.current, void_reason: "Synthetic void")
        regular_run!(company, "2026-11-16", "2026-11-30", "2026-12-01", correction_status: "correction", run_purpose: "correction",
          source_pay_period: source)

        # November's only payday was Nov 15; December's are Dec 1, 15 and 31.
        expect(LoanSchedules::NextPayday.for(loan, after: nov15)).to eq(d("2026-12-15"))
      end
    end

    describe "review round 4: the next scheduled payday orders a month's pay dates by date" do
      it "counts a later period paid earlier in the month" do
        employee = sample_employee!(company, "Ash")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        nov15 = semimonthly("2026-11-15")
        regular_run!(company, "2026-11-16", "2026-11-30", "2026-12-20")
        regular_run!(company, "2026-12-01", "2026-12-15", "2026-12-15")

        # December pays Dec 15, Dec 20 and Dec 31: the second is Dec 20.
        expect(LoanSchedules::NextPayday.for(loan, after: nov15)).to eq(d("2026-12-20"))
      end

      it "skips a duplicate pay date when it finds the month's second payday" do
        employee = sample_employee!(company, "Bay")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        nov30 = semimonthly("2026-11-30")
        regular_run!(company, "2026-12-01", "2026-12-15", "2026-12-15")
        regular_run!(company, "2026-12-01", "2026-12-15", "2026-12-15")

        expect(LoanSchedules::NextPayday.for(loan, after: nov30)).to eq(d("2026-12-31"))
      end
    end

    describe "thread 6: a calendar question blocks only runs with a scheduled-loan line waiting on it" do
      it "is informational on a run whose loans all deduct every payday" do
        every = sample_employee!(company, "Oak")
        legacy_scheduled_loan!(every, actor: actor, schedule: LoanSchedules::EVERY_PAYDAY)
        off_grid = calculate_run!(regular_run!(company, "2026-11-01", "2026-11-20", "2026-11-20"), [ every ])
        board = LoanSchedules::RunBoard.new(off_grid)
        expect(board.payload[:cards]).to contain_exactly(include(type: "needs_review", blocking: false))
        expect(board.blocking_messages).to be_empty
        expect { approve_run!(off_grid, actor) }.not_to raise_error

        scheduled = sample_employee!(company, "Pine")
        legacy_scheduled_loan!(scheduled, actor: actor)
        other = calculate_run!(regular_run!(company, "2026-12-01", "2026-12-20", "2026-12-20"), [ scheduled ])
        expect(LoanSchedules::RunBoard.new(other).payload[:cards]).to contain_exactly(include(type: "needs_review", blocking: true))
      end
    end

    describe "thread 7: one loan's due never skips another loan's installment (§4.3 already_recorded)" do
      let(:first) { sample_employee!(company, "Avery") }
      let(:second) { sample_employee!(company, "Blake") }
      let!(:loan_a) { legacy_scheduled_loan!(first, actor: actor, name: "Truck loan") }
      let!(:loan_b) { legacy_scheduled_loan!(second, actor: actor, name: "Phone loan") }
      let(:nov15) { semimonthly("2026-11-15") }

      def record_november_due!(loan)
        LoanSchedules::Ledger.append!(loan, entry_type: "due", amount: 100, due_month: d("2026-11-01"),
          slot_pay_date: d("2026-11-15"), pay_period: nov15)
      end

      it "offers and applies 'no scheduled installment' only when every loan on the run has November's due" do
        record_november_due!(loan_a)
        nov30 = calculate_run!(semimonthly("2026-11-30"), [ first, second ])
        expect { decide!(nov30, actor, "not_scheduled_payday") }.to raise_error(LoanSchedules::Decisions::Invalid)
        card = LoanSchedules::RunBoard.new(nov30.reload).payload[:cards].find { |candidate| candidate[:type] == "already_recorded" }
        expect(card[:actions]).to eq(%w[change_pay_date void_and_redo])

        # A decision recorded anyway (say, before B joined the run) is not applied.
        PayPeriodLoanScheduleDecision.create!(pay_period: nov30, decision: "not_scheduled_payday", covers: [],
          reason: "Synthetic decision reason", decided_by: actor)
        context = LoanSchedules::RunContext.new(nov30.reload)
        expect(context.slot).to include(status: "scheduled")
        expect(context.line_for(loan_b, payroll_item: item_for(nov30, second))).to have_attributes(slot_status: "scheduled", target: 100)
        expect(context.line_for(loan_a, payroll_item: item_for(nov30, first))).to have_attributes(blocked_reason: "already_recorded")
      end

      it "still allows it once every loan on the run has the month's due" do
        record_november_due!(loan_a)
        record_november_due!(loan_b)
        nov30 = calculate_run!(semimonthly("2026-11-30"), [ first, second ])
        expect { decide!(nov30, actor, "not_scheduled_payday") }.not_to raise_error
        expect(LoanSchedules::RunContext.new(nov30.reload).slot).to include(status: "not_scheduled", basis: "staff_decision")
      end
    end

    describe "thread 8: the net-pay floor protects a child-support mirror by its source field (B6)" do
      it "cuts the scheduled loan, not child support, when the mirror reuses an 'other' deduction type" do
        employee = sample_employee!(company, "Gale")
        loan = legacy_scheduled_loan!(employee, actor: actor)
        DeductionType.create!(company: company, name: "Payroll Field: Child Support (Post Tax)", category: "post_tax",
          sub_category: "other", active: true)
        definition = create(:payroll_field_definition, company: company, name: "Child Support", kind: "deduction",
          category: "child_support", tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: 50)
        EmployeePayrollField.create!(employee: employee, payroll_field_definition: definition, amount: 50, active: true)
        commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)

        nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ], hours: { employee => 6 })
        item = item_for(nov30, employee)
        mirror = item.payroll_item_deductions.find { |row| row.deduction_type.name == "Payroll Field: Child Support (Post Tax)" }
        expect(mirror.deduction_type.sub_category).to eq("other")
        expect(mirror.amount).to eq(50)
        expect(item.payroll_item_field_entries.find_by!(payroll_field_definition: definition).amount).to eq(50)
        expect(loan_row(nov30, employee, loan)).to be_between(0.01, 99.99)
        expect(item.net_pay).to eq(0)
      end
    end

    describe "thread 9: a contractor's accepted worksheet amount for a scheduled loan is withheld (§5.3)" do
      let(:contractor) { create(:employee, company: company, first_name: "Reed", last_name: "Sample", employment_type: "contractor", pay_rate: 2_000) }

      it "posts the override once, keeps an explicit $0 skip and the default target" do
        _field, loan = field_loan!(contractor, name: "Contractor loan")
        commit_run!(calculate_run!(semimonthly("2026-11-15"), [ contractor ]), actor)
        nov30 = semimonthly("2026-11-30")

        calculate_run!(nov30, [ contractor ], named: { contractor => { loan => 40 } })
        expect(item_for(nov30, contractor).payroll_item_deductions.where(employee_loan_id: loan.id).pluck(:amount)).to eq([ 40 ])
        expect(schedule_line(nov30, loan)).to have_attributes(target: 100, requested: 40, taken: 40)

        calculate_run!(nov30, [ contractor ], named: { contractor => { loan => 0 } })
        expect(loan_row(nov30, contractor, loan)).to eq(0)
        expect(schedule_line(nov30, loan)).to have_attributes(requested: 0, taken: 0)

        calculate_run!(nov30, [ contractor ])
        expect(loan_row(nov30, contractor, loan)).to eq(100)
        commit_run!(nov30, actor)
        expect(loan.reload.current_balance).to eq(400)
        expect(owed(loan)).to eq(0)
      end
    end

    describe "thread 12: an explicit $0 in the linked manual field beside a direct amount (§5.5 step 3)" do
      it "calculates and commits with the loan skipped and the direct amount kept" do
        employee = sample_employee!(company, "Hale")
        field, loan = field_loan!(employee, name: "Field loan")
        commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
        nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
        entry = item_for(nov30, employee).payroll_item_field_entries.find_by!(payroll_field_definition: field)
        entry.update!(source: "manual", amount: 0, metadata: entry.metadata.merge("loan_requested_amount" => "0.00"))

        calculate_run!(nov30, [ employee ], loan_deduction: { employee => 5 })
        expect(loan_row(nov30, employee, loan)).to eq(0)
        expect(item_for(nov30, employee).loan_deduction).to eq(5)
        expect(schedule_line(nov30, loan)).to have_attributes(target: 100, requested: 0, taken: 0)
        commit_run!(nov30, actor)
        expect(owed(loan)).to eq(100)
      end
    end
  end
end
