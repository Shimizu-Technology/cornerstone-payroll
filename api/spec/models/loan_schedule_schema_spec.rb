# frozen_string_literal: true

require "rails_helper"

# Database guards for loan deduction schedules (docs/payroll/
# LOAN_DEDUCTION_SCHEDULES.md §3.2). Each check goes straight to SQL where it
# matters, so a model validation can't hide a missing constraint.
RSpec.describe "Loan deduction schedule schema" do
  let!(:company) { create(:company) }
  let!(:actor) { create(:user, company: company) }
  let!(:employee) { create(:employee, company: company) }
  let!(:period) { create(:pay_period, company: company) }
  let!(:item) { create(:payroll_item, company: company, employee: employee, pay_period: period) }
  let!(:activation) { schedule_activation!(company, actor) }
  let!(:loan) { scheduled_loan!(employee, actor: actor) }
  let(:connection) { ActiveRecord::Base.connection }

  def sql_error(&block)
    expect { ActiveRecord::Base.transaction(requires_new: true, &block) }.to raise_error(ActiveRecord::StatementInvalid)
  end

  def insert_entry(**columns)
    values = { company_id: loan.company_id, employee_loan_id: loan.id, entry_type: "due", amount: 100,
      due_month: "2024-01-01", slot_pay_date: "2024-01-19", pay_period_id: period.id, created_at: Time.current }.merge(columns)
    connection.execute("INSERT INTO employee_loan_schedule_entries (#{values.keys.join(', ')}) " \
      "VALUES (#{values.values.map { |value| connection.quote(value) }.join(', ')}) RETURNING id").first.fetch("id")
  end

  def insert_decision(**columns)
    values = { company_id: company.id, pay_period_id: period.id, decision: "scheduled_payday", covers: "[]",
      reason: "Confirmed with the client", decided_by_id: actor.id, created_at: Time.current, updated_at: Time.current }.merge(columns)
    connection.execute("INSERT INTO pay_period_loan_schedule_decisions (#{values.keys.join(', ')}) " \
      "VALUES (#{values.values.map { |value| connection.quote(value) }.join(', ')}) RETURNING id").first.fetch("id")
  end

  describe "employee_loans.deduction_schedule" do
    it "defaults every existing and new loan to every payday" do
      plain = EmployeeLoan.create!(employee: employee, company: company, name: "Advance", original_amount: 100,
        current_balance: 100, payment_amount: 25)
      expect(plain.reload.deduction_schedule).to eq("every_payday")
    end

    it "rejects an unknown schedule at the database" do
      plain = loan
      sql_error { connection.execute("UPDATE employee_loans SET deduction_schedule = 'monthly' WHERE id = #{plain.id}") }
      expect(plain.tap { |record| record.deduction_schedule = "monthly" }).not_to be_valid
    end

    # R3-B1: a CHECK passes when it evaluates to NULL, so a nil amount must be ruled out explicitly.
    it "rejects a scheduled loan with a nil or zero payment amount at the database" do
      scheduled = loan
      sql_error { connection.execute("UPDATE employee_loans SET payment_amount = NULL WHERE id = #{scheduled.id}") }
      sql_error { connection.execute("UPDATE employee_loans SET payment_amount = 0 WHERE id = #{scheduled.id}") }
      expect(scheduled.reload.payment_amount).to eq(100)
      expect(scheduled.tap { |record| record.payment_amount = nil }).not_to be_valid
    end

    it "still allows an every-payday balance-tracked loan without a payment amount" do
      plain = EmployeeLoan.create!(employee: employee, company: company, name: "Older loan", original_amount: 100,
        current_balance: 100, payment_amount: nil)
      expect(plain.reload.payment_amount).to be_nil
    end
  end

  describe "employee_loan_schedule_entries" do
    it "is append-only" do
      id = insert_entry
      sql_error { connection.execute("UPDATE employee_loan_schedule_entries SET amount = 1 WHERE id = #{id}") }
      sql_error { connection.execute("DELETE FROM employee_loan_schedule_entries WHERE id = #{id}") }
      sql_error { connection.execute("TRUNCATE employee_loan_schedule_entries") }
      expect(EmployeeLoanScheduleEntry.find(id)).to be_readonly
    end

    # R2-N1 (N1): a due's slot pay date is in its own month, on PostgreSQL.
    it "rejects a due whose slot pay date is outside its due month, or a month that doesn't start on the 1st" do
      sql_error { insert_entry(slot_pay_date: "2024-02-01") }
      sql_error { insert_entry(due_month: "2024-01-15", slot_pay_date: "2024-01-19") }
      sql_error { insert_entry(pay_period_id: nil) }
      expect(insert_entry).to be_present
    end

    it "allows one due per loan and month, one entry per loan transaction, and one reversal per waiver" do
      insert_entry
      sql_error { insert_entry(amount: 50) }

      transaction = loan.loan_transactions.create!(transaction_type: "payment", source: "manual", amount: 10,
        balance_before: 1_000, balance_after: 990, transaction_date: Date.new(2024, 1, 19))
      payment = { entry_type: "payment", amount: 10, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
        loan_transaction_id: transaction.id }
      insert_entry(**payment)
      sql_error { insert_entry(**payment) }

      waiver = insert_entry(entry_type: "waiver", amount: 5, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
        reason: "Approved hardship waiver", recorded_by_id: actor.id)
      reversal = { entry_type: "waiver_reversal", amount: 5, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
        reason: "Waived by mistake", recorded_by_id: actor.id, reverses_entry_id: waiver }
      insert_entry(**reversal)
      sql_error { insert_entry(**reversal) }
    end

    it "requires the evidence each entry type carries" do
      base = { due_month: nil, slot_pay_date: nil, pay_period_id: nil }
      sql_error { insert_entry(**base, entry_type: "payment", amount: 10) }
      sql_error { insert_entry(**base, entry_type: "waiver", amount: 10, recorded_by_id: actor.id, reason: "no") }
      sql_error { insert_entry(**base, entry_type: "waiver", amount: 10, reason: "Approved hardship waiver") }
      sql_error { insert_entry(**base, entry_type: "waiver_reversal", amount: 10, recorded_by_id: actor.id, reason: "Waived by mistake") }
      sql_error { insert_entry(amount: 0) }
      sql_error { insert_entry(entry_type: "interest") }
    end

    it "keeps entries on their loan's company" do
      other = create(:company)
      sql_error { insert_entry(company_id: other.id) }
    end
  end

  describe "pay_period_loan_schedule_decisions" do
    # R3-S4: a missed-month decision always names its loans; no other decision names any.
    it "requires a non-empty covers list for take_missed_month and an empty one otherwise" do
      sql_error { insert_decision(decision: "take_missed_month", covers: "[]") }
      sql_error { insert_decision(decision: "take_missed_month", covers: '{"employee_loan_id": 1}') }
      sql_error { insert_decision(covers: %([{"employee_loan_id": #{loan.id}, "month": "2024-01-01"}])) }
      expect(insert_decision(decision: "take_missed_month",
        covers: %([{"employee_loan_id": #{loan.id}, "month": "2024-01-01"}]))).to be_present

      expect(PayPeriodLoanScheduleDecision.new(pay_period: period, decided_by: actor, decision: "take_missed_month",
        covers: [], reason: "Take the missed month")).not_to be_valid
    end

    it "allows one active slot decision per run but several missed-month decisions" do
      insert_decision
      sql_error { insert_decision(decision: "not_scheduled_payday") }
      2.times do |index|
        insert_decision(decision: "take_missed_month", covers: %([{"employee_loan_id": #{loan.id + index}, "month": "2024-01-01"}]))
      end
      expect(PayPeriodLoanScheduleDecision.where(pay_period: period).count).to eq(3)
    end

    it "lets only the revoke fields change, once, with a reason" do
      id = insert_decision
      sql_error { connection.execute("UPDATE pay_period_loan_schedule_decisions SET reason = 'Changed my mind' WHERE id = #{id}") }
      sql_error { connection.execute("UPDATE pay_period_loan_schedule_decisions SET revoked_at = now() WHERE id = #{id}") }
      connection.execute("UPDATE pay_period_loan_schedule_decisions SET revoked_at = now(), revoked_by_id = #{actor.id}, " \
        "revoke_reason = 'Pay date corrected' WHERE id = #{id}")
      sql_error { connection.execute("UPDATE pay_period_loan_schedule_decisions SET revoke_reason = 'Another reason' WHERE id = #{id}") }
      expect(PayPeriodLoanScheduleDecision.find(id)).not_to be_active
    end

    # R2-N2: deleting a draft run deletes its lines first, then its decisions.
    it "is deleted with a draft run that was never approved, together with its lines" do
      decision = PayPeriodLoanScheduleDecision.create!(pay_period: period, decided_by: actor, decision: "scheduled_payday",
        reason: "Confirmed with the client")
      schedule_line!(item: item, loan: loan, activation: activation, decision: decision, slot_basis: "staff_decision")

      period.destroy!

      expect(PayPeriodLoanScheduleDecision.where(id: decision.id)).to be_empty
      expect(PayrollItemLoanScheduleLine.where(employee_loan_id: loan.id)).to be_empty
    end

    it "refuses a decision delete on a run that was ever approved, unapproved or committed" do
      { approved_at: Time.current, unapproved_at: Time.current, committed_at: Time.current }.each do |column, value|
        run = create(:pay_period, company: company, start_date: Date.new(2024, 2, 1), end_date: Date.new(2024, 2, 14),
          pay_date: Date.new(2024, 2, 16))
        id = insert_decision(pay_period_id: run.id)
        run.update_columns(column => value)
        sql_error { connection.execute("DELETE FROM pay_period_loan_schedule_decisions WHERE id = #{id}") }
        run.update_columns(column => nil, status: "approved")
        sql_error { connection.execute("DELETE FROM pay_period_loan_schedule_decisions WHERE id = #{id}") }
        run.update_columns(status: "draft")
        connection.execute("DELETE FROM pay_period_loan_schedule_decisions WHERE id = #{id}")
      end
    end
  end

  describe "payroll_item_loan_schedule_lines" do
    it "keeps one line per paycheck and loan, with a consistent status and amounts" do
      schedule_line!(item: item, loan: loan, activation: activation)
      expect { schedule_line!(item: item, loan: loan, activation: activation) }.to raise_error(ActiveRecord::RecordNotUnique)

      other = scheduled_loan!(employee, name: "Tool loan")
      line = schedule_line!(item: item, loan: other, activation: activation)
      sql_error { line.update_columns(taken: 101) }
      sql_error { line.update_columns(slot_status: "blocked") }
      sql_error { line.update_columns(blocked_reason: "missed_month") }
      sql_error { line.update_columns(slot_month: Date.new(2024, 1, 2)) }
      sql_error { line.update_columns(missed: {}) }
      line.update_columns(slot_status: "blocked", blocked_reason: "missed_month", target: 0, taken: 0)
    end

    it "deletes a paycheck's lines with the paycheck" do
      schedule_line!(item: item, loan: loan, activation: activation)
      item.destroy!
      expect(PayrollItemLoanScheduleLine.where(employee_loan_id: loan.id)).to be_empty
    end
  end

  describe "EmployeeLoan delete guards (R2-S5)" do
    it "refuses a loan with a schedule line or a schedule entry instead of failing on the foreign key" do
      schedule_line!(item: item, loan: loan, activation: activation)
      expect(loan.destroy).to be(false)
      expect(loan.errors.full_messages.join).to match(/loan schedule lines/i)

      other = scheduled_loan!(employee, name: "Tool loan")
      due_entry!(other, pay_period: period)
      expect(other.destroy).to be(false)
      expect(EmployeeLoan.where(id: [ loan.id, other.id ]).count).to eq(2)
    end
  end
end
