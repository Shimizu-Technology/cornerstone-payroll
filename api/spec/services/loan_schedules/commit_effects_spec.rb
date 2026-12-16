# frozen_string_literal: true

require "rails_helper"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.5 (R2-B1, B2, B3): approve and
# commit check every scheduled line against a fresh computation, then write
# dues before payments.
RSpec.describe LoanSchedules::CommitEffects do
  before { ensure_verified_test_tax_years(2026) }

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:actor) { setup.last }
  let(:employee) { sample_employee!(company, "Parker") }
  let!(:loan) { legacy_scheduled_loan!(employee, actor: actor) }

  before do
    turn_on_loan_schedules!(company, actor)
    commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
  end

  def semimonthly(pay)
    pay = Date.iso8601(pay)
    start = pay.day == 15 ? pay.change(day: 1) : pay.change(day: 16)
    regular_run!(company, start.iso8601, pay.iso8601, pay.iso8601)
  end

  def commit!(run)
    PayPeriodLifecycleService.new(pay_period: run.reload, actor: actor).commit!
  end

  it "writes the due before the payment, through the real commit, with no schedule-changed error (R2-B1)" do
    nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
    entries = EmployeeLoanScheduleEntry.where(employee_loan_id: loan.id, pay_period_id: nov30.id).order(:id)
    expect(entries.pluck(:entry_type, :amount)).to eq([ [ "due", 100 ], [ "payment", 100 ] ])
    expect(entries.last.loan_transaction).to have_attributes(payroll_item_id: PayrollItem.find_by!(pay_period_id: nov30.id).id)
  end

  it "is idempotent on re-entry: the run's own due is left out of step 1 and not written twice" do
    nov30 = commit_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
    expect { described_class.new(nov30.reload).apply! }.not_to change(EmployeeLoanScheduleEntry, :count)
  end

  it "rolls everything back when a later step fails, and a retry commits once" do
    nov30 = approve_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
    calls = 0
    allow_any_instance_of(EmployeeLoan).to receive(:record_payment!).and_wrap_original do |original, **args|
      calls += 1
      raise ArgumentError, "Synthetic failure after step 2" if calls == 1

      original.call(**args)
    end
    expect { commit!(nov30) }.to raise_error(ArgumentError, /Synthetic failure/)
    expect(EmployeeLoanScheduleEntry.where(pay_period_id: nov30.id)).to be_empty
    expect(nov30.reload.status).to eq("approved")
    commit!(nov30)
    expect(EmployeeLoanScheduleEntry.where(pay_period_id: nov30.id).pluck(:entry_type)).to eq(%w[due payment])
  end

  it "refuses a loan put on a schedule after calculation (set mismatch)" do
    other = legacy_scheduled_loan!(employee, actor: actor, name: "Tool loan", amount: 25, schedule: LoanSchedules::EVERY_PAYDAY)
    nov30 = approve_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
    LoanSchedules.with_open_switch!(company) { other.reload.update!(deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH) }
    expect { commit!(nov30) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError,
      "Scheduled loans changed since this payroll was calculated (Tool loan for Parker Sample). " \
      "Unapprove and recalculate this payroll before committing.")
  end

  it "refuses a payment amount changed after approval (drift)" do
    nov30 = approve_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
    LoanSchedules.with_open_switch!(company) { loan.reload.update!(payment_amount: 120) }
    expect { commit!(nov30) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Truck loan: repayment schedule changed/)
  end

  it "refuses when another run committed this month's installment first" do
    nov30 = approve_run!(calculate_run!(semimonthly("2026-11-30"), [ employee ]), actor)
    LoanSchedules::Ledger.append!(loan.reload, entry_type: "due", amount: 100, due_month: Date.new(2026, 11, 1),
      slot_pay_date: Date.new(2026, 11, 15), pay_period: PayPeriod.find_by!(company: company, pay_date: Date.new(2026, 11, 15)))
    expect { commit!(nov30) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /repayment schedule changed/)
  end

  it "stops approve and commit on a needs_review line" do
    CompanyPaySchedule.where(company: company).update_all(confirmation_status: "needs_confirmation")
    nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
    expect(schedule_line(nov30, loan).slot_status).to eq("needs_review")
    expect { approve_run!(nov30, actor) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError,
      /November's scheduled loan payday needs review/)
    nov30.update_columns(status: "approved", approved_at: Time.current)
    expect { commit!(nov30) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /needs review/)

    decide!(nov30.tap { |run| run.update_columns(status: "calculated", approved_at: nil) }, actor, "scheduled_payday")
    commit_run!(calculate_run!(nov30, [ employee ]), actor)
    expect(schedule_line(nov30, loan)).to have_attributes(slot_status: "scheduled", slot_basis: "staff_decision", taken: 100)
  end
end
