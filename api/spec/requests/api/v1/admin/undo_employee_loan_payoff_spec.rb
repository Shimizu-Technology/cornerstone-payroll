# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Undoing an employee loan payoff", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:actor) { setup.last }
  let(:employee) { sample_employee!(company, "Avery") }
  let(:schedule) { LoanSchedules::EVERY_PAYDAY }
  let(:loan) { legacy_scheduled_loan!(employee, actor: actor, amount: 45.25, balance: 312.47, schedule: schedule) }
  let(:payoff_date) { Date.new(2026, 11, 20) }
  let(:undo_date) { Date.new(2026, 11, 24) }
  let(:reason) { "Selected the wrong employee" }
  let(:controller) { Api::V1::Admin::EmployeeLoansController }

  around do |example|
    travel_to(Time.utc(2026, 11, 23, 22)) { example.run } # November 24 in Guam.
  end

  before do
    allow_any_instance_of(controller).to receive(:current_user).and_return(actor)
    allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(controller).to receive(:current_company).and_return(company)
  end

  def submit_undo(target = loan, **params)
    post "/api/v1/admin/employee_loans/#{target.id}/undo_paid_off", params: params, as: :json
  end

  def preview
    get "/api/v1/admin/employee_loans/#{loan.id}", as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.dig("loan", "payoff_undo")
  end

  def report_at(date, scope = nil)
    InstallmentLoanReportBuilder.new(company, as_of_date: date, pay_period_scope: scope).loans.sole
  end

  def expect_no_reversal_after_refusal(**params)
    expect { submit_undo(**params) }.not_to change(LoanTransaction, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(loan.reload).to be_paid_off
  end

  it "restores exactly $287.10 by adding one manual adjustment and audits the reason" do
    loan.record_payment!(amount: 25.37.to_d, date: payoff_date - 1)
    loan.mark_paid_off!(date: payoff_date, notes: "Original payoff", recorded_by: actor)
    payment = loan.loan_transactions.last
    before = payment.attributes
    proposal = preview
    expect(proposal).to include("allowed" => true, "kind" => "marked_paid_off", "payoff_date" => "2026-11-20",
      "balance_to_restore" => "287.10", "carry_to_restore" => "0.00")

    expect {
      submit_undo(status: "active", reason: " #{reason} ", expected_version: proposal.fetch("version"))
    }.to change(LoanTransaction, :count).by(1)
    expect(response).to have_http_status(:ok), response.body
    expect(loan.reload).to have_attributes(status: "active", current_balance: 287.10.to_d, paid_off_date: nil)
    expect(payment.reload.attributes).to eq(before)
    expect(payment.reversal).to have_attributes(transaction_type: "adjustment", source: "manual",
      amount: 287.10.to_d, balance_before: 0.to_d, balance_after: 287.10.to_d, transaction_date: undo_date,
      recorded_by: actor, notes: "Payoff undone: #{reason}", pay_period_id: nil, payroll_item_id: nil)
    expect(response.parsed_body.dig("loan", "transactions").last).to include("reverses_transaction_id" => payment.id)
    audit = AuditLog.where(action: "employee_loans#undo_paid_off", record_id: loan.id).sole
    expect(audit).to have_attributes(user: actor, company: company)
    expect(audit.metadata).to include("reason" => reason, "status" => "active", "payoff_transaction_id" => payment.id)

    expect { submit_undo(status: "active", reason: reason) }.not_to change(LoanTransaction, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to eq("error" => "This loan is no longer paid off.", "code" => "loan_no_longer_paid_off")
    expect(AuditLog.where(action: "employee_loans#undo_paid_off", record_id: loan.id).count).to eq(1)
  end

  it "undoes a capped Record Payment that brought the balance to zero" do
    post "/api/v1/admin/employee_loans/#{loan.id}/record_payment",
      params: { amount: "400.00", date: payoff_date.to_s, notes: "Marked paid off" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("loan", "payoff_undo")).to include("allowed" => true, "kind" => "recorded_payment",
      "payoff_date" => "2026-11-20", "balance_to_restore" => "312.47")

    submit_undo(status: "active", reason: reason)
    expect(response).to have_http_status(:ok), response.body
    expect(loan.reload.current_balance).to eq(312.47.to_d)
    expect(loan.loan_transactions.last.reverses_transaction.amount).to eq(312.47.to_d)
  end

  it "restores a paused loan to $312.47 without starting deductions" do
    loan.suspend!
    loan.mark_paid_off!(date: payoff_date)
    submit_undo(status: "suspended", reason: reason)

    expect(response).to have_http_status(:ok), response.body
    expect(loan.reload).to have_attributes(status: "suspended", current_balance: 312.47.to_d, paid_off_date: nil)
    expect(loan.scheduled_payment_for(pay_date: undo_date + 1, requested_amount: 45.25)).to eq(0)
  end

  it "reopens a zero-dollar Mark without writing a transaction and preserves its historical payoff status" do
    loan.update!(current_balance: 0)
    post "/api/v1/admin/employee_loans/#{loan.id}/mark_paid_off", params: { date: payoff_date.to_s }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(preview).to include("allowed" => true, "kind" => "marked_paid_off", "balance_to_restore" => "0.00")
    expect { submit_undo(status: "suspended", reason: reason) }.not_to change(LoanTransaction, :count)

    expect(response).to have_http_status(:ok), response.body
    expect(loan.reload).to have_attributes(status: "suspended", current_balance: 0.to_d, paid_off_date: nil)
    expect(report_at(payoff_date + 1)).to include(status_as_of: "paid_off", paid_off_date_as_of: payoff_date, balance_as_of: 0.to_d)
    expect(report_at(undo_date)).to include(status_as_of: "suspended", balance_as_of: 0.to_d)
  end

  it "requires both an explicit next status and a reason" do
    loan.mark_paid_off!(date: payoff_date)
    expect_no_reversal_after_refusal(reason: reason)
    expect(response.parsed_body["error"]).to include("Choose whether")
    expect_no_reversal_after_refusal(status: "paid_off", reason: reason)
    expect_no_reversal_after_refusal(status: "active", reason: " ")
    expect(response.parsed_body["error"]).to eq("Enter a reason for undoing this payoff.")
  end

  it "refuses a payoff posted by payroll" do
    run = regular_run!(company, "2026-11-01", "2026-11-15", "2026-11-15")
    item = create(:payroll_item, pay_period: run, employee: employee, company: company)
    loan.record_payment!(amount: 312.47.to_d, date: run.pay_date, pay_period: run, payroll_item: item)

    explanation = "Payroll paid off this loan. Void or correct that payroll to restore the balance."
    expect(preview).to eq("allowed" => false, "reason" => explanation)
    expect_no_reversal_after_refusal(status: "active", reason: reason)
    expect(response.parsed_body["error"]).to eq(explanation)
  end

  it "refuses a saved payoff followed by a later entry even if that entry is backdated" do
    loan.mark_paid_off!(date: payoff_date)
    loan.loan_transactions.create!(transaction_type: "adjustment", amount: 1.19, balance_before: 0,
      balance_after: 1.19, transaction_date: payoff_date - 1)

    expect(preview).to eq("allowed" => false, "reason" => EmployeeLoan::PAYOFF_CHANGED_MESSAGE)
    expect_no_reversal_after_refusal(status: "active", reason: reason)
    expect(response.parsed_body["error"]).to eq(EmployeeLoan::PAYOFF_CHANGED_MESSAGE)
  end

  it "refuses a stale request from a dialog opened before a new payoff" do
    loan.mark_paid_off!(date: payoff_date)
    earlier = preview.fetch("version")
    submit_undo(status: "active", reason: reason, expected_version: earlier)
    expect(response).to have_http_status(:ok)

    travel 1.minute
    loan.reload.mark_paid_off!
    expect_no_reversal_after_refusal(status: "active", reason: reason, expected_version: earlier)
    expect(response.parsed_body["error"]).to eq(EmployeeLoan::PAYOFF_CHANGED_MESSAGE)
  end

  it "refuses a recurring deduction without a balance" do
    recurring = legacy_scheduled_loan!(employee, actor: actor, schedule: schedule, name: "Recurring deduction",
      tracking_mode: "recurring_no_balance")
    submit_undo(recurring, status: "active", reason: reason)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("without a balance")
    expect(recurring.reload).to be_active
  end

  it "scopes the lookup to the selected company" do
    other_company = create(:company)
    other_employee = sample_employee!(other_company, "Blair")
    foreign = legacy_scheduled_loan!(other_employee, actor: actor, schedule: schedule)
    foreign.mark_paid_off!(date: payoff_date)

    expect { submit_undo(foreign, status: "active", reason: reason) }.not_to change(LoanTransaction, :count)
    expect(response).to have_http_status(:not_found)
    expect(foreign.reload).to be_paid_off
  end

  %w[client employee].each do |role|
    it "denies the #{role} role access to the staff action" do
      restricted = create(:user, company: company, role: role)
      allow_any_instance_of(controller).to receive(:current_user).and_return(restricted)
      loan.mark_paid_off!(date: payoff_date)

      expect { submit_undo(status: "active", reason: reason) }.not_to change(LoanTransaction, :count)
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "preserves before, between and after report balances and the original payoff date" do
    loan.record_payment!(amount: 25.37.to_d, date: payoff_date - 2)
    loan.mark_paid_off!(date: payoff_date)
    submit_undo(status: "active", reason: reason)
    expect(response).to have_http_status(:ok), response.body

    [ nil, company.pay_periods.client_finished ].each do |scope|
      before = report_at(payoff_date - 1, scope)
      between = report_at(payoff_date + 1, scope)
      after = report_at(undo_date, scope)
      expect(before).to include(status_as_of: "active", balance_as_of: 287.10.to_d)
      expect(between).to include(status_as_of: "paid_off", balance_as_of: 0.to_d, paid_off_date_as_of: payoff_date)
      expect(after).to include(status_as_of: "active", balance_as_of: 287.10.to_d, paid_off_date_as_of: nil)
      expect([ before, between, after ].map { |snapshot| snapshot.fetch(:transactions).length }).to eq([ 1, 2, 3 ])
    end
  end

  it "reports the Nov 10 closing payment on Nov 12 after another payoff on Nov 20" do
    first_payoff = Date.new(2026, 11, 10)
    travel_to(Time.utc(2026, 11, 10, 1))
    loan.mark_paid_off!(date: first_payoff)
    travel_to(Time.utc(2026, 11, 15, 1))
    submit_undo(status: "active", reason: reason)
    expect(response).to have_http_status(:ok), response.body
    travel_to(Time.utc(2026, 11, 20, 1))
    loan.reload.mark_paid_off!

    [ nil, company.pay_periods.client_finished ].each do |scope|
      expect(report_at(Date.new(2026, 11, 12), scope)).to include(
        status_as_of: "paid_off", balance_as_of: 0.to_d, paid_off_date_as_of: first_payoff)
      expect(report_at(Date.new(2026, 11, 15), scope)).to include(status_as_of: "active", balance_as_of: 312.47.to_d)
      expect(report_at(Date.new(2026, 11, 20), scope)).to include(status_as_of: "paid_off", paid_off_date_as_of: payoff_date)
    end
  end

  context "payroll and carried installments" do
    before { ensure_verified_test_tax_years(2026) }

    it "reopens $312.47 and $45.25 carried, then the next scheduled payroll takes $90.50" do
      turn_on_loan_schedules!(company, actor)
      scheduled = legacy_scheduled_loan!(employee, actor: actor, name: "Equipment loan", amount: 45.25, balance: 312.47)
      first = regular_run!(company, "2026-10-01", "2026-10-15", "2026-10-15")
      second = regular_run!(company, "2026-10-16", "2026-10-31", "2026-10-31")
      commit_run!(calculate_run!(first, [ employee ]), actor)
      commit_run!(calculate_run!(second, [ employee ], named: { employee => { scheduled => 0 } }), actor)
      expect(owed(scheduled)).to eq(45.25.to_d)

      scheduled.mark_paid_off!(date: payoff_date)
      payment = scheduled.loan_transactions.last
      expect(owed(scheduled)).to eq(0)
      carry_payment = scheduled.schedule_entries.find_by!(loan_transaction: payment)
      submit_undo(scheduled, status: "active", reason: reason)
      expect(response).to have_http_status(:ok), response.body
      expect(scheduled.reload.current_balance).to eq(312.47.to_d)
      expect(owed(scheduled)).to eq(45.25.to_d)
      expect(scheduled.schedule_entries.find_by!(reverses_entry: carry_payment)).to have_attributes(
        entry_type: "payment_reversal", amount: 45.25.to_d, loan_transaction: payment.reversal, pay_period_id: nil)
      expect(carry_payment.reload.amount).to eq(45.25.to_d)

      first_next = regular_run!(company, "2026-11-01", "2026-11-15", "2026-11-15")
      second_next = regular_run!(company, "2026-11-16", "2026-11-30", "2026-11-30")
      commit_run!(calculate_run!(first_next, [ employee ]), actor)
      workbook = PayrollImport::LoanReconciliation.new(employee: employee, pay_date: second_next.pay_date, pay_period: second_next,
        source_row: { loan_deduction: "90.50", installment_payment: "90.50", installment_beginning_balance: "312.47",
          installment_estimated_ending_balance: "221.97" }).call
      expect(workbook).to include(errors: [], direct_loan_deduction: 0.to_d)
      expect(workbook[:matches]).to contain_exactly(include(employee_loan_id: scheduled.id, amount: 90.50.to_d))

      commit_run!(calculate_run!(second_next, [ employee ]), actor)
      expect(loan_row(second_next, employee, scheduled)).to eq(90.50.to_d)
      expect(scheduled.reload.current_balance).to eq(221.97.to_d)
      expect(owed(scheduled)).to eq(0)
    end

    it "keeps an approved scheduled run frozen and uses its existing recalculate guard" do
      turn_on_loan_schedules!(company, actor)
      scheduled = legacy_scheduled_loan!(employee, actor: actor, name: "Equipment loan")
      first = regular_run!(company, "2026-11-01", "2026-11-15", "2026-11-15")
      commit_run!(calculate_run!(first, [ employee ]), actor)
      scheduled.reload.mark_paid_off!(date: payoff_date)
      calculate_run!(regular_run!(company, "2026-10-01", "2026-10-15", "2026-10-15"), [ employee ])
      approved = approve_run!(calculate_run!(regular_run!(company, "2026-11-16", "2026-11-30", "2026-11-30"), [ employee ]), actor)

      submit_undo(scheduled, status: "active", reason: reason)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("affected_payrolls").pluck("id")).to eq([ approved.id ])
      expect(approved.reload).to be_approved
      expect(PayrollItemLoanScheduleLine.exists?(pay_period_id: approved.id, employee_loan_id: scheduled.id)).to be(false)
      expect { commit_run!(approved, actor) }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Unapprove and recalculate/)
      expect(approved.reload).to be_approved
      expect(scheduled.reload.current_balance).to eq(1_000.to_d)
      expect(loan_row(approved, employee, scheduled)).to eq(0)
    end

    it "does not add carry to an every-payday deduction and reduces carry only as the balance falls below it" do
      turn_on_loan_schedules!(company, actor)
      scheduled = legacy_scheduled_loan!(employee, actor: actor, name: "Equipment loan", amount: 45.25, balance: 100)
      first = regular_run!(company, "2026-10-01", "2026-10-15", "2026-10-15")
      second = regular_run!(company, "2026-10-16", "2026-10-31", "2026-10-31")
      commit_run!(calculate_run!(first, [ employee ]), actor)
      commit_run!(calculate_run!(second, [ employee ], named: { employee => { scheduled => 0 } }), actor)
      scheduled.reload.mark_paid_off!(date: payoff_date)
      scheduled.update!(deduction_schedule: LoanSchedules::EVERY_PAYDAY)
      submit_undo(scheduled, status: "active", reason: reason)
      expect(response).to have_http_status(:ok), response.body
      expect(owed(scheduled)).to eq(45.25.to_d)

      next_run = regular_run!(company, "2026-11-16", "2026-11-30", "2026-11-30")
      commit_run!(calculate_run!(next_run, [ employee ]), actor)
      expect(loan_row(next_run, employee, scheduled)).to eq(45.25.to_d)
      expect(scheduled.reload.current_balance).to eq(54.75.to_d)
      expect(owed(scheduled)).to eq(45.25.to_d)

      later_run = regular_run!(company, "2026-12-01", "2026-12-15", "2026-12-15")
      commit_run!(calculate_run!(later_run, [ employee ]), actor)
      expect(loan_row(later_run, employee, scheduled)).to eq(45.25.to_d)
      expect(scheduled.reload.current_balance).to eq(9.50.to_d)
      expect(owed(scheduled)).to eq(9.50.to_d)
    end

    it "leaves committed, approved, calculated and draft runs as saved until an editable run is calculated" do
      loan
      committed = commit_run!(calculate_run!(regular_run!(company, "2026-10-01", "2026-10-15", "2026-10-15"), [ employee ]), actor)
      expect(loan_row(committed, employee, loan)).to eq(45.25.to_d)
      loan.reload.mark_paid_off!(date: payoff_date)
      approved = approve_run!(calculate_run!(regular_run!(company, "2026-11-01", "2026-11-15", "2026-11-15"), [ employee ]), actor)
      calculated = calculate_run!(regular_run!(company, "2026-11-16", "2026-11-30", "2026-11-30"), [ employee ])
      draft = regular_run!(company, "2026-12-01", "2026-12-15", "2026-12-15")
      skip = calculate_run!(regular_run!(company, "2026-12-16", "2026-12-31", "2026-12-31"), [ employee ], named: { employee => { loan => 0 } })
      other_employee = sample_employee!(company, "Blair")
      absent = calculate_run!(regular_run!(company, "2026-10-16", "2026-10-31", "2026-10-31"), [ other_employee ])
      runs = [ committed, approved, calculated, draft, skip, absent ]
      states = runs.map { |run| run.reload.attributes }
      items = PayrollItem.where(pay_period_id: runs.map(&:id)).order(:id).map(&:attributes)

      submit_undo(status: "active", reason: reason)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("affected_payrolls")).to eq([
        { "id" => approved.id, "company_id" => company.id, "start_date" => "2026-11-01", "end_date" => "2026-11-15", "status" => "approved" },
        { "id" => calculated.id, "company_id" => company.id, "start_date" => "2026-11-16", "end_date" => "2026-11-30", "status" => "calculated" }
      ])
      expect(loan.reload.current_balance).to eq(267.22.to_d)
      expect(runs.map { |run| run.reload.attributes }).to eq(states)
      expect(PayrollItem.where(pay_period_id: runs.map(&:id)).order(:id).map(&:attributes)).to eq(items)
      expect(loan_row(approved, employee, loan)).to eq(0)
      expect(loan_row(calculated, employee, loan)).to eq(0)
      expect(loan_row(calculate_run!(calculated, [ employee ]), employee, loan)).to eq(45.25.to_d)
      expect(loan_row(calculate_run!(draft, [ employee ]), employee, loan)).to eq(45.25.to_d)
      expect(loan_row(committed, employee, loan)).to eq(45.25.to_d)
    end

    it "lists nothing when Undo leaves deductions paused, then uses the same notice when staff resume" do
      loan.mark_paid_off!(date: payoff_date)
      approved = approve_run!(calculate_run!(regular_run!(company, "2026-11-16", "2026-11-30", "2026-11-30"), [ employee ]), actor)
      saved = approved.reload.attributes

      submit_undo(status: "suspended", reason: reason)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("affected_payrolls")).to eq([])

      post "/api/v1/admin/employee_loans/#{loan.id}/reactivate", params: { notes: "Resume deductions" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("affected_payrolls").sole).to include("id" => approved.id, "status" => "approved")
      expect(approved.reload.attributes).to eq(saved)
      expect(loan_row(approved, employee, loan)).to eq(0)
    end

    it "leaves out a parallel comparison, which is never committed" do
      loan.mark_paid_off!(date: payoff_date)
      run = calculate_run!(regular_run!(company, "2026-11-16", "2026-11-30", "2026-11-30"), [ employee ])
      run.update_columns(parallel_run: true)

      submit_undo(status: "active", reason: reason)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("affected_payrolls")).to eq([])
    end

    it "reports a saved undo and a saved resume truthfully when the open payrolls can't be checked" do
      loan.mark_paid_off!(date: payoff_date)
      allow_any_instance_of(LoanPayrollRecalculation).to receive(:affected_payrolls)
        .and_raise(LoanSchedules::Ledger::InvariantViolation, "ledger check")

      submit_undo(status: "active", reason: reason)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("affected_payrolls" => nil)
      expect(loan.reload).to have_attributes(status: "active", current_balance: 312.47.to_d)

      loan.suspend!
      post "/api/v1/admin/employee_loans/#{loan.id}/reactivate", params: {}, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("affected_payrolls" => nil)
      expect(loan.reload.status).to eq("active")
    end
  end
end
