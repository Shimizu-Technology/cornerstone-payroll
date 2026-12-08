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

  it "uses the target in configured_loan_due? and the add-back restore amount, carry included" do
    nov15 = semimonthly("2026-11-15")
    nov30 = semimonthly("2026-11-30")
    expect(PayrollImport::ImportService.new(nov15, actor: actor).send(:configured_loan_due?, employee.reload)).to be(false)
    expect(PayrollImport::ImportService.new(nov30, actor: actor).send(:configured_loan_due?, employee.reload)).to be(true)
    restore = PayrollImport::AddBackRestore.new(pay_period: nov30, employee: employee, actor: actor)
    expect(restore.send(:scheduled_amount, loan.reload)).to eq(100)
    expect(PayrollImport::AddBackRestore.new(pay_period: nov15, employee: employee, actor: actor).send(:scheduled_amount, loan)).to eq(0)

    # October's installment carried: the scheduled payday restores $200
    # (the target, not the $100 installment), and the first payday still $0.
    commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
    expect(PayrollImport::AddBackRestore.new(pay_period: nov30, employee: employee, actor: actor)
      .send(:scheduled_amount, loan.reload)).to eq(200)
    expect(PayrollImport::AddBackRestore.new(pay_period: nov15, employee: employee, actor: actor)
      .send(:scheduled_amount, loan)).to eq(0)
  end

  it "requires a new review when the reconciled target changes between preview and apply" do
    commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
    commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
    nov30 = semimonthly("2026-11-30")
    service = PayrollImport::ImportService.new(nov30, actor: actor)
    workbook = [ { last_name: "Sample", first_name: "Quinn", loan_deduction: 200, installment_payment: 200,
      installment_beginning_balance: 1_000 } ]
    preview = service.preview(excel_records: workbook, pdf_records: [])
    expect(preview[:matched].first[:loan_reconciliation_matches]).to contain_exactly(include(employee_loan_id: loan.id, amount: 200))

    # The carry is waived before apply: the target is now $100.
    LoanSchedules::Waiver.call(loan: loan.reload, actor: actor, reason: "Synthetic hardship waiver")
    result = service.apply!(matched: preview[:matched])
    expect(result[:errors]).to contain_exactly(include(employee_id: employee.id, error: /Preview the import again before applying/))
    expect(nov30.payroll_items.where(employee_id: employee.id)).to be_empty

    # Previewed again, the $100 match applies.
    workbook.first.merge!(loan_deduction: 100, installment_payment: 100)
    again = service.preview(excel_records: workbook, pdf_records: [])
    expect(service.apply!(matched: again[:matched])[:errors]).to be_empty
    expect(nov30.payroll_items.where(employee_id: employee.id)).to exist
  end

  it "requires a new review when the loan moves back to every payday between preview and apply" do
    commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), actor)
    commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), actor)
    nov30 = semimonthly("2026-11-30")
    service = PayrollImport::ImportService.new(nov30, actor: actor)
    workbook = [ { last_name: "Sample", first_name: "Quinn", loan_deduction: 200, installment_payment: 200,
      installment_beginning_balance: 1_000 } ]
    preview = service.preview(excel_records: workbook, pdf_records: [])

    # The carry is waived and the loan goes back to every payday: the
    # previewed $200 no longer matches.
    LoanSchedules::Waiver.call(loan: loan.reload, actor: actor, reason: "Synthetic hardship waiver")
    loan.reload.update!(deduction_schedule: LoanSchedules::EVERY_PAYDAY)
    result = service.apply!(matched: preview[:matched])
    expect(result[:errors]).to contain_exactly(include(employee_id: employee.id, error: /Preview the import again before applying/))
    expect(nov30.payroll_items.where(employee_id: employee.id)).to be_empty
  end

  it "reports a collect-only amount as a mismatch, not a final payment, and keeps the final-payment warning" do
    commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 80 } }), actor)
    bonus = regular_run!(company, "2026-11-01", "2026-11-06", "2026-11-06", run_purpose: "bonus", includes_recurring_items: false,
      includes_base_salary: false)
    decide!(bonus, actor, "collect_carried_on_run")
    result = reconcile(bonus.reload, 100)
    expect(result[:warnings]).to be_empty
    expect(result[:errors]).to eq([ "Truck loan is $20.00 for this payday, but the workbook says $100.00. " \
      "Update the named schedule in Cornerstone or correct the workbook." ])

    final = sample_employee!(company, "Lark")
    final_loan = legacy_scheduled_loan!(final, actor: actor, balance: 20)
    nov30 = semimonthly("2026-11-30")
    capped = PayrollImport::LoanReconciliation.new(employee: final.reload, pay_date: nov30.pay_date, pay_period: nov30, source_row: {
      loan_deduction: 100, installment_payment: 100, installment_beginning_balance: 20
    }).call
    expect(capped[:errors]).to be_empty
    expect(capped[:warnings]).to eq([ "Truck loan's final scheduled $100.00 payment will be capped to the remaining $20.00 balance." ])
    expect(capped[:matches]).to contain_exactly(include(employee_loan_id: final_loan.id, amount: 20))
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
