# frozen_string_literal: true

require "rails_helper"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.1 (B7, R2-B5): the payroll
# import services expect a scheduled loan's full target for the run.
RSpec.describe "Payroll imports with scheduled loans" do
  before { ensure_verified_test_tax_years(2026) }

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:actor) { setup.last }
  let(:employee) { sample_employee!(company, "Quinn") }
  let!(:loan) { legacy_scheduled_loan!(employee, actor: actor) }

  before { turn_on_loan_schedules!(company, actor) }

  def semimonthly(pay)
    pay = Date.iso8601(pay)
    start = pay.day == 15 ? pay.change(day: 1) : pay.change(day: 16)
    regular_run!(company, start.iso8601, pay.iso8601, pay.iso8601)
  end

  def reconcile(run, payment)
    PayrollImport::LoanReconciliation.new(employee: employee.reload, pay_date: run.pay_date, pay_period: run, source_row: {
      loan_deduction: payment, installment_payment: payment, installment_beginning_balance: loan.reload.current_balance
    }).call
  end

  it "expects $0 on a payday that isn't scheduled: a workbook installment is an error, not a capped warning" do
    nov15 = semimonthly("2026-11-15")
    result = reconcile(nov15, 100)
    expect(result[:warnings]).to be_empty
    expect(result[:errors]).to eq([ "Truck loan is $0.00 for this payday, but the workbook says $100.00. " \
      "Update the named schedule in Cornerstone or correct the workbook." ])
    expect(reconcile(nov15, 0)[:errors]).to be_empty
  end

  it "expects the full target on the scheduled payday and names the split when the workbook leaves the carry out" do
    commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
    commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
    nov30 = semimonthly("2026-11-30")
    expect(reconcile(nov30, 100)[:errors]).to eq([ "Truck loan is $200.00 ($100.00 scheduled + $100.00 carried) for this payday, " \
      "but the workbook says $100.00. Update the named schedule in Cornerstone or correct the workbook." ])
    expect(reconcile(nov30, 200)).to include(errors: [], matches: [ include(employee_loan_id: loan.id, amount: 200) ])
  end

  it "uses the target in configured_loan_due? and the add-back restore amount" do
    nov15 = semimonthly("2026-11-15")
    nov30 = semimonthly("2026-11-30")
    expect(PayrollImport::ImportService.new(nov15, actor: actor).send(:configured_loan_due?, employee.reload)).to be(false)
    expect(PayrollImport::ImportService.new(nov30, actor: actor).send(:configured_loan_due?, employee.reload)).to be(true)
    restore = PayrollImport::AddBackRestore.new(pay_period: nov30, employee: employee, actor: actor)
    expect(restore.send(:scheduled_amount, loan.reload)).to eq(100)
    expect(PayrollImport::AddBackRestore.new(pay_period: nov15, employee: employee, actor: actor).send(:scheduled_amount, loan)).to eq(0)
  end

  it "keeps today's results for an every-payday loan" do
    every = legacy_scheduled_loan!(sample_employee!(company, "Rowan"), actor: actor, schedule: LoanSchedules::EVERY_PAYDAY)
    nov15 = semimonthly("2026-11-15")
    result = PayrollImport::LoanReconciliation.new(employee: every.employee, pay_date: nov15.pay_date, pay_period: nov15, source_row: {
      loan_deduction: 100, installment_payment: 100, installment_beginning_balance: 1_000
    }).call
    expect(result).to include(errors: [], warnings: [], matches: [ include(employee_loan_id: every.id, amount: 100) ])
  end
end
