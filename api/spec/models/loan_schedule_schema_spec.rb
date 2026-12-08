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

  def errors_for(record, attribute)
    record.validate
    record.errors[attribute]
  end

  # With a name, the error must come from that constraint, index or guard, so
  # an unrelated database error can't pass the example.
  def sql_error(name = nil, &block)
    expectation = expect { ActiveRecord::Base.transaction(requires_new: true, &block) }
    return expectation.to raise_error(ActiveRecord::StatementInvalid) unless name

    expectation.to raise_error(ActiveRecord::StatementInvalid, /#{Regexp.escape(name)}/)
  end

  def loan_payment!(target = loan, amount: 10, type: "payment", reverses: nil)
    target.loan_transactions.create!(transaction_type: type, source: reverses ? "payroll" : "manual", amount: amount,
      balance_before: 1_000, balance_after: type == "addition" ? 1_000 + amount : 1_000 - amount,
      transaction_date: Date.new(2024, 1, 19), reverses_transaction: reverses)
  end

  def reversal_of!(payment, target = loan)
    target.loan_transactions.create!(transaction_type: "adjustment", source: "payroll", amount: payment.amount,
      balance_before: 990, balance_after: 1_000, transaction_date: Date.new(2024, 1, 20), reverses_transaction: payment)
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
    it "rejects a scheduled loan with a nil, zero or NaN payment amount at the database" do
      scheduled = loan
      %w[NULL 0 'NaN'].each do |amount|
        sql_error("employee_loans_scheduled_payment_amount") do
          connection.execute("UPDATE employee_loans SET payment_amount = #{amount} WHERE id = #{scheduled.id}")
        end
      end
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

    it "allows one due per loan and month, one entry per loan transaction, and one reversal per payment or waiver" do
      insert_entry
      sql_error("idx_loan_schedule_one_due_per_month") { insert_entry(amount: 50) }

      transaction = loan_payment!
      payment = { entry_type: "payment", amount: 10, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
        loan_transaction_id: transaction.id }
      payment_id = insert_entry(**payment)
      sql_error("idx_loan_schedule_entries_loan_transaction") { insert_entry(**payment) }

      # A payment has one reversal transaction, so a second payment reversal
      # can only reuse it.
      reversal_transaction = reversal_of!(transaction)
      payment_reversal = { entry_type: "payment_reversal", amount: 10, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
        reverses_entry_id: payment_id, loan_transaction_id: reversal_transaction.id }
      insert_entry(**payment_reversal)
      sql_error("idx_loan_schedule_entries_") { insert_entry(**payment_reversal) }

      waiver = insert_entry(entry_type: "waiver", amount: 5, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
        reason: "Approved hardship waiver", recorded_by_id: actor.id)
      reversal = { entry_type: "waiver_reversal", amount: 5, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
        reason: "Waived by mistake", recorded_by_id: actor.id, reverses_entry_id: waiver }
      insert_entry(**reversal)
      sql_error("idx_loan_schedule_entries_reverses_entry") { insert_entry(**reversal) }
    end

    it "requires the evidence each entry type carries" do
      base = { due_month: nil, slot_pay_date: nil, pay_period_id: nil }
      payment_id = insert_entry(**base, entry_type: "payment", amount: 10, loan_transaction_id: loan_payment!.id)
      # Each check below uses a transaction no entry names yet, so only the
      # named check can reject it.
      sql_error("loan_schedule_entries_payment_transaction") { insert_entry(**base, entry_type: "payment", amount: 10) }
      # Only payments and payment reversals name a loan transaction.
      sql_error("loan_schedule_entries_payment_transaction") { insert_entry(loan_transaction_id: loan_payment!.id) }
      sql_error("loan_schedule_entries_payment_transaction") do
        insert_entry(**base, entry_type: "waiver", amount: 5, reason: "Approved hardship waiver", recorded_by_id: actor.id,
          loan_transaction_id: loan_payment!.id)
      end
      # A payment reversal names the payment it reverses; nothing but a reversal names one; never itself.
      sql_error("loan_schedule_entries_reversal_link") do
        insert_entry(**base, entry_type: "payment_reversal", amount: 10, loan_transaction_id: loan_payment!.id)
      end
      sql_error("loan_schedule_entries_reversal_link") { insert_entry(reverses_entry_id: payment_id) }
      next_id = connection.select_value("SELECT last_value + 1 FROM employee_loan_schedule_entries_id_seq")
      sql_error("loan_schedule_entries_not_self_reversal") do
        insert_entry(**base, id: next_id, entry_type: "waiver_reversal", amount: 5, reason: "Waived by mistake",
          recorded_by_id: actor.id, reverses_entry_id: next_id)
      end
      sql_error("loan_schedule_entries_waiver_reason") do
        insert_entry(**base, entry_type: "waiver", amount: 10, recorded_by_id: actor.id, reason: "no")
      end
      sql_error("loan_schedule_entries_waiver_reason") do
        insert_entry(**base, entry_type: "waiver", amount: 10, recorded_by_id: actor.id, reason: "    x")
      end
      sql_error("loan_schedule_entries_waiver_reason") { insert_entry(**base, entry_type: "waiver", amount: 10, reason: "Approved hardship waiver") }
      sql_error("loan_schedule_entries_reversal_link") do
        insert_entry(**base, entry_type: "waiver_reversal", amount: 10, recorded_by_id: actor.id, reason: "Waived by mistake")
      end
      sql_error("loan_schedule_entries_amount_positive") { insert_entry(amount: 0) }
      sql_error("loan_schedule_entries_amount_positive") { insert_entry(amount: "NaN") }
      sql_error("loan_schedule_entries_type_check") { insert_entry(**base, entry_type: "interest") }
    end

    it "trims a waiver reason before checking its length, as the database does" do
      due_entry!(loan, pay_period: period)
      waiver = EmployeeLoanScheduleEntry.new(employee_loan: loan, entry_type: "waiver", amount: 5, reason: "    x",
        recorded_by: actor)
      expect(errors_for(waiver, :reason)).to be_present
      expect { LoanSchedules::Ledger.append!(loan, entry_type: "waiver", amount: 5, reason: "    x", recorded_by: actor) }
        .to raise_error(ActiveRecord::RecordInvalid)

      saved = LoanSchedules::Ledger.append!(loan, entry_type: "waiver", amount: 5, reason: "  Approved hardship waiver  ",
        recorded_by: actor)
      expect(saved.reload.reason).to eq("Approved hardship waiver")
    end

    # A payment entry lowers the carried amount, so it must name money the
    # employee repaid: never an advance, an adjustment or a reversal.
    describe "payment transaction kinds" do
      before { due_entry!(loan, pay_period: period) }

      let(:base) { { entry_type: "payment", amount: 30, due_month: nil, slot_pay_date: nil, pay_period_id: nil } }

      it "rejects an advance, an adjustment or a reversal as a payment at the database and in the model" do
        payment = loan_payment!(amount: 30)
        [ loan_payment!(amount: 30, type: "addition"), loan_payment!(amount: 30, type: "adjustment"), reversal_of!(payment) ]
          .each do |transaction|
            sql_error("loan_schedule_entries_payment_transaction_kind") { insert_entry(**base, loan_transaction_id: transaction.id) }
            entry = EmployeeLoanScheduleEntry.new(employee_loan: loan, entry_type: "payment", amount: 30, loan_transaction: transaction)
            expect(errors_for(entry, :loan_transaction)).to include("must be a loan payment")
            expect { LoanSchedules::Ledger.append!(loan, entry_type: "payment", amount: 30, loan_transaction: transaction) }
              .to raise_error(ActiveRecord::RecordInvalid)
          end
        expect(LoanSchedules::Ledger.owed(loan)).to eq(100)

        insert_entry(**base, loan_transaction_id: payment.id)
        expect(LoanSchedules::Ledger.owed(loan)).to eq(70)
      end

      # The entry is the part of a repayment applied to the schedule, so it
      # can be smaller than the payment, never larger.
      it "refuses a payment entry larger than its loan payment at the database and in the model" do
        small = loan_payment!(amount: 30)
        sql_error("loan_schedule_entries_payment_amount") { insert_entry(**base, amount: 100, loan_transaction_id: small.id) }
        entry = EmployeeLoanScheduleEntry.new(employee_loan: loan, entry_type: "payment", amount: 100, loan_transaction: small)
        expect(errors_for(entry, :amount)).to include("can't exceed the loan payment's amount")
        expect { LoanSchedules::Ledger.append!(loan, entry_type: "payment", amount: 100, loan_transaction: small) }
          .to raise_error(ActiveRecord::RecordInvalid)
        expect(LoanSchedules::Ledger.owed(loan)).to eq(100)
      end

      it "allows a payment entry smaller than a larger manual payment" do
        manual = loan_payment!(amount: 300)
        entry = EmployeeLoanScheduleEntry.new(employee_loan: loan, entry_type: "payment", amount: 100, loan_transaction: manual)
        expect(entry).to be_valid
        LoanSchedules::Ledger.append!(loan, entry_type: "payment", amount: 100, loan_transaction: manual)
        expect(LoanSchedules::Ledger.owed(loan)).to eq(0)
      end

      it "allows a payment entry equal to or smaller than its loan payment at the database" do
        insert_entry(**base, amount: 30, loan_transaction_id: loan_payment!(amount: 30).id)
        insert_entry(**base, amount: 70, loan_transaction_id: loan_payment!(amount: 300).id)
        expect(LoanSchedules::Ledger.owed(loan)).to eq(0)
      end

      it "rejects a payment reversal that doesn't name the reversal of that payment's transaction at the database" do
        payment = loan_payment!(amount: 30)
        other = loan_payment!(amount: 30)
        payment_id = insert_entry(**base, loan_transaction_id: payment.id)
        insert_entry(**base, loan_transaction_id: other.id)
        reversal = base.merge(entry_type: "payment_reversal", reverses_entry_id: payment_id)
        own_reversal = reversal_of!(payment)
        other_reversal = reversal_of!(other)
        adjustment = loan_payment!(amount: 30, type: "adjustment")

        sql_error("loan_schedule_entries_reversal_transaction") { insert_entry(**reversal, loan_transaction_id: other_reversal.id) }
        sql_error("loan_schedule_entries_reversal_transaction") { insert_entry(**reversal, loan_transaction_id: adjustment.id) }
        sql_error("loan_schedule_entries_reversal_target") { insert_entry(**reversal, amount: 10, loan_transaction_id: own_reversal.id) }
        insert_entry(**reversal, loan_transaction_id: own_reversal.id)
      end

      it "rejects a reversal of the wrong entry type at the database" do
        payment_id = insert_entry(**base, loan_transaction_id: loan_payment!(amount: 30).id)
        waiver_id = insert_entry(entry_type: "waiver", amount: 30, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
          reason: "Approved hardship waiver", recorded_by_id: actor.id)

        sql_error("loan_schedule_entries_reversal_target") do
          insert_entry(entry_type: "waiver_reversal", amount: 30, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
            reason: "Waived by mistake", recorded_by_id: actor.id, reverses_entry_id: payment_id)
        end
        sql_error("loan_schedule_entries_reversal_target") do
          insert_entry(**base, entry_type: "payment_reversal", reverses_entry_id: waiver_id,
            loan_transaction_id: loan_payment!(amount: 30, type: "adjustment").id)
        end
      end
    end

    it "keeps entries on their loan's company" do
      other = create(:company)
      sql_error { insert_entry(company_id: other.id) }
    end

    # S1: a reversal and its loan transaction stay on the entry's own loan and company.
    describe "cross-loan and cross-company links" do
      let(:other_company) { create(:company) }
      let(:other_loan) do
        scheduled_loan!(create(:employee, company: other_company), name: "Other client loan").tap do |target|
          due_entry!(target, pay_period: create(:pay_period, company: other_company))
        end
      end
      let(:sibling_loan) { scheduled_loan!(employee, actor: actor, name: "Tool loan") }

      def payment_on(target, amount: 10)
        transaction = target.loan_transactions.create!(transaction_type: "payment", source: "manual", amount: amount,
          balance_before: 1_000, balance_after: 1_000 - amount, transaction_date: Date.new(2024, 1, 19))
        [ transaction, LoanSchedules::Ledger.append!(target, entry_type: "payment", amount: amount, loan_transaction: transaction) ]
      end

      def reversal_transaction(target, original)
        target.loan_transactions.create!(transaction_type: "adjustment", source: "payroll", amount: original.amount,
          balance_before: 990, balance_after: 1_000, transaction_date: Date.new(2024, 1, 20), reverses_transaction: original)
      end

      def waiver_on(target)
        LoanSchedules::Ledger.append!(target, entry_type: "waiver", amount: 5, reason: "Approved hardship waiver",
          recorded_by: actor)
      end

      before do
        due_entry!(loan, pay_period: period)
        due_entry!(sibling_loan, pay_period: period)
      end

      it "rejects a reversal of another company's or another loan's entry at the database" do
        foreign_transaction, foreign_payment = TenantScope.as_system(reason: "Cross-company spec") { payment_on(other_loan) }
        _, sibling_payment = payment_on(sibling_loan)
        own_transaction, = payment_on(loan)
        base = { entry_type: "payment_reversal", amount: 10, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
          loan_transaction_id: reversal_transaction(loan, own_transaction).id }

        sql_error { insert_entry(**base, reverses_entry_id: foreign_payment.id) }
        sql_error { insert_entry(**base, reverses_entry_id: sibling_payment.id) }
        sql_error { insert_entry(**base, company_id: other_company.id, reverses_entry_id: foreign_payment.id) }
        expect(foreign_transaction).to be_persisted
      end

      it "rejects a reversal of the wrong type, a partial amount, or another loan's entry in the model" do
        own_transaction, own_payment = payment_on(loan)
        _, sibling_payment = payment_on(sibling_loan)
        waiver = waiver_on(loan)
        reversal_record = reversal_transaction(loan, own_transaction)
        reversal = ->(**attributes) do
          EmployeeLoanScheduleEntry.new({ employee_loan: loan, entry_type: "payment_reversal", amount: 10,
            loan_transaction: reversal_record, reverses_entry: own_payment }.merge(attributes))
        end

        expect(reversal.call).to be_valid
        expect(errors_for(reversal.call(reverses_entry: waiver), :reverses_entry)).to be_present
        expect(errors_for(reversal.call(reverses_entry: sibling_payment), :reverses_entry)).to be_present
        expect(errors_for(reversal.call(amount: 4), :amount)).to include("must be the full payment amount")
        expect(errors_for(reversal.call(reverses_entry: nil), :reverses_entry_id)).to be_present

        waiver_reversal = EmployeeLoanScheduleEntry.new(employee_loan: loan, entry_type: "waiver_reversal", amount: 5,
          reason: "Waived by mistake", recorded_by: actor, reverses_entry: own_payment)
        expect(errors_for(waiver_reversal, :reverses_entry)).to be_present
        waiver_reversal.reverses_entry = waiver
        expect(waiver_reversal).to be_valid
      end

      it "rejects a loan transaction on another loan at the database" do
        sibling_transaction = loan_payment!(sibling_loan, amount: 8)
        sql_error("fk_loan_schedule_entries_loan_transaction") do
          insert_entry(entry_type: "payment", amount: 8, due_month: nil, slot_pay_date: nil, pay_period_id: nil,
            loan_transaction_id: sibling_transaction.id)
        end
        expect(sibling_loan.schedule_entries.where(entry_type: "payment")).to be_empty
      end

      it "rejects a loan transaction on another loan or another company in the model" do
        foreign_transaction, = TenantScope.as_system(reason: "Cross-company spec") { payment_on(other_loan, amount: 7) }
        sibling_transaction, = payment_on(sibling_loan, amount: 8)
        payment = ->(transaction) { EmployeeLoanScheduleEntry.new(employee_loan: loan, entry_type: "payment", amount: 7, loan_transaction: transaction) }

        expect(errors_for(payment.call(foreign_transaction), :loan_transaction)).to include("must be on the same loan")
        expect(errors_for(payment.call(sibling_transaction), :loan_transaction)).to include("must be on the same loan")
        expect { LoanSchedules::Ledger.append!(loan, entry_type: "payment", amount: 7, loan_transaction: foreign_transaction) }
          .to raise_error(ActiveRecord::RecordInvalid)
        expect(loan.schedule_entries.where(entry_type: "payment")).to be_empty
      end

      it "rejects a payment reversal whose loan transaction doesn't reverse the payment's transaction in the model" do
        own_transaction, own_payment = payment_on(loan)
        other_transaction, = payment_on(loan, amount: 20)
        wrong_reversal = reversal_transaction(loan, other_transaction)
        reversal = ->(transaction) do
          EmployeeLoanScheduleEntry.new(employee_loan: loan, entry_type: "payment_reversal", amount: 10,
            loan_transaction: transaction, reverses_entry: own_payment)
        end

        expect(errors_for(reversal.call(wrong_reversal), :loan_transaction))
          .to include("must reverse the payment's loan transaction")
        expect(errors_for(reversal.call(other_transaction), :loan_transaction))
          .to include("must reverse the payment's loan transaction")
        expect(reversal.call(reversal_transaction(loan, own_transaction))).to be_valid
      end

      it "rejects a paycheck for another employee or another run in the model" do
        own_transaction, = payment_on(loan)
        coworker_item = create(:payroll_item, company: company, employee: create(:employee, company: company), pay_period: period)
        other_period = create(:pay_period, company: company, start_date: period.end_date + 1, end_date: period.end_date + 14,
          pay_date: period.pay_date + 14)
        later_item = create(:payroll_item, company: company, employee: employee, pay_period: other_period)
        payment = ->(**attributes) do
          EmployeeLoanScheduleEntry.new({ employee_loan: loan, entry_type: "payment", amount: 10,
            loan_transaction: own_transaction, pay_period: period, payroll_item: item }.merge(attributes))
        end

        expect(errors_for(payment.call(payroll_item: coworker_item), :payroll_item))
          .to include("must be the loan employee's paycheck")
        expect(errors_for(payment.call(payroll_item: later_item), :payroll_item)).to include("must be on the entry's run")
        expect(errors_for(payment.call(pay_period: nil), :payroll_item)).to include("must be on the entry's run")
        expect(errors_for(payment.call, :payroll_item)).to be_empty
        expect(errors_for(payment.call(payroll_item: nil), :payroll_item)).to be_empty
      end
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

    # The deferred check runs at commit; SET CONSTRAINTS runs it now, inside the example's transaction.
    def check_deferred_now
      connection.execute("SET CONSTRAINTS pay_period_loan_schedule_decisions_deleted_with_run IMMEDIATE")
    end

    it "refuses a decision delete that leaves its never-approved draft run in place" do
      id = insert_decision
      sql_error("loan_schedule_decisions_deleted_with_run") do
        connection.execute("DELETE FROM pay_period_loan_schedule_decisions WHERE id = #{id}")
        check_deferred_now
      end
      expect(PayPeriodLoanScheduleDecision.where(id: id)).to exist
    end

    it "allows the decision delete when the draft run is deleted in the same transaction" do
      id = insert_decision
      ActiveRecord::Base.transaction(requires_new: true) do
        period.destroy!
        check_deferred_now
      end
      expect(PayPeriodLoanScheduleDecision.where(id: id)).to be_empty
    end

    # S2: a decision is revoked only while its run can still be recalculated.
    describe "revoking" do
      def revoke_sql(id)
        "UPDATE pay_period_loan_schedule_decisions SET revoked_at = now(), revoked_by_id = #{actor.id}, " \
          "revoke_reason = 'Pay date corrected' WHERE id = #{id}"
      end

      def run_with(index, **columns)
        start = Date.new(2024, 3, 1) + (14 * index)
        create(:pay_period, company: company, start_date: start, end_date: start + 13, pay_date: start + 14)
          .tap { |run| run.update_columns(columns) }
      end

      it "is refused on an approved, committed or retired run" do
        [
          { status: "approved", approved_at: Time.current },
          { status: "committed", approved_at: Time.current, committed_at: Time.current },
          { status: "retired_history", retired_to_historical_import_batch_id: create(:historical_import_batch, company: company).id },
          { status: "calculated", committed_at: Time.current }
        ].each_with_index do |columns, index|
          id = insert_decision(pay_period_id: run_with(index, **columns).id)
          expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(revoke_sql(id)) } }
            .to raise_error(ActiveRecord::StatementInvalid, /revoked only on a draft or calculated payroll/)
          expect(PayPeriodLoanScheduleDecision.find(id)).to be_active
        end
      end

      it "is allowed on a draft or calculated run" do
        %w[draft calculated].each_with_index do |status, index|
          id = insert_decision(pay_period_id: run_with(index, status: status).id)
          connection.execute(revoke_sql(id))
          expect(PayPeriodLoanScheduleDecision.find(id)).not_to be_active
        end
      end
    end

    # N4: covers months are real firsts of the month, and each pair appears once.
    it "validates covered months as dates and rejects a repeated loan and month" do
      decision = ->(covers) do
        PayPeriodLoanScheduleDecision.new(pay_period: period, decided_by: actor, decision: "take_missed_month",
          covers: covers, reason: "Take the missed month")
      end
      expect(decision.call([ { "employee_loan_id" => loan.id, "month" => "2024-01-01" } ])).to be_valid
      expect(decision.call([ { "employee_loan_id" => loan.id, "month" => "2024-13-01" } ])).not_to be_valid
      expect(decision.call([ { "employee_loan_id" => loan.id, "month" => "2024-02-15" } ])).not_to be_valid
      duplicate = decision.call([
        { "employee_loan_id" => loan.id, "month" => "2024-01-01" }, { "employee_loan_id" => loan.id.to_s, "month" => "2024-01-01" }
      ])
      expect(errors_for(duplicate, :covers)).to include("must name each loan and month once")
      expect(decision.call([
        { "employee_loan_id" => loan.id, "month" => "2024-01-01" }, { "employee_loan_id" => loan.id, "month" => "2024-02-01" }
      ])).to be_valid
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
      # taken <= target is true for NaN on both sides, so only the finite check can reject that row.
      %i[scheduled_amount missed_amount carried_in target requested].each do |column|
        sql_error("loan_schedule_lines_amounts_finite") { line.update_columns(column => "NaN") }
      end
      sql_error("loan_schedule_lines_amounts_finite") { line.update_columns(taken: "NaN", target: "NaN") }
      line.update_columns(slot_status: "blocked", blocked_reason: "missed_month", target: 0, taken: 0, requested: nil)
    end

    # The approval snapshot: lines change only while the run can still be recalculated.
    describe "approval freeze" do
      let!(:line) { schedule_line!(item: item, loan: loan, activation: activation) }

      def freeze_run!(**columns)
        period.update_columns(columns)
      end

      it "refuses a line insert, update or delete on an approved, committed or retired run" do
        other = scheduled_loan!(employee, name: "Tool loan")
        [
          { status: "approved", approved_at: Time.current },
          { status: "committed", approved_at: Time.current, committed_at: Time.current },
          { status: "retired_history", retired_to_historical_import_batch_id: create(:historical_import_batch, company: company).id },
          { status: "calculated", committed_at: Time.current }
        ].each_with_index do |columns, index|
          start = Date.new(2024, 3, 1) + (14 * index)
          run = create(:pay_period, company: company, start_date: start, end_date: start + 13, pay_date: start + 14)
          run_item = create(:payroll_item, company: company, employee: employee, pay_period: run)
          frozen = schedule_line!(item: run_item, loan: loan, activation: activation)
          run.update_columns(columns)

          sql_error("loan_schedule_lines_frozen") { frozen.update_columns(taken: 0) }
          sql_error("loan_schedule_lines_frozen") { connection.execute("DELETE FROM payroll_item_loan_schedule_lines WHERE id = #{frozen.id}") }
          sql_error("loan_schedule_lines_frozen") { schedule_line!(item: run_item, loan: other, activation: activation) }
          expect(frozen.reload.taken).to eq(100)
        end
        sql_error("payroll_item_loan_schedule_lines can't be truncated") do
          connection.execute("TRUNCATE payroll_item_loan_schedule_lines")
        end
      end

      it "still allows a draft or calculated rebuild" do
        rebuilt = line
        %w[draft calculated].each do |status|
          freeze_run!(status: status)
          rebuilt.update!(taken: 50)
          rebuilt.destroy!
          rebuilt = schedule_line!(item: item, loan: loan, activation: activation)
        end
        expect(rebuilt.reload.taken).to eq(100)
      end

      it "lets a paycheck with lines leave an approved run once the approval is invalidated" do
        freeze_run!(status: "approved", approved_at: Time.current, approved_by_id: actor.id)
        sql_error("loan_schedule_lines_frozen") { item.destroy! }

        period.reload.invalidate_calculation!(reason: "A payroll employee row was removed after calculation.")
        item.reload.destroy!
        expect(PayrollItemLoanScheduleLine.where(id: line.id)).to be_empty
      end
    end

    # S1: a line's decision, paycheck, activation and pay schedule belong to the line's own run and company.
    describe "cross-run and cross-company links" do
      let(:other_company) { create(:company) }
      let!(:line) { schedule_line!(item: item, loan: loan, activation: activation) }
      let(:other_run) do
        create(:pay_period, company: company, start_date: Date.new(2024, 3, 1), end_date: Date.new(2024, 3, 14),
          pay_date: Date.new(2024, 3, 15))
      end

      def decision_on(run, decision: "scheduled_payday", covers: [])
        PayPeriodLoanScheduleDecision.create!(pay_period: run, decided_by: actor, decision: decision, covers: covers,
          reason: "Confirmed with the client")
      end

      it "rejects a decision from another run or another company at the database" do
        other_period_decision = decision_on(other_run)
        foreign_decision = TenantScope.as_system(reason: "Cross-company spec") do
          decision_on(create(:pay_period, company: other_company), decision: "not_scheduled_payday")
        end
        sql_error { line.update_columns(decision_id: other_period_decision.id) }
        sql_error { line.update_columns(decision_id: foreign_decision.id) }
        line.update_columns(decision_id: decision_on(period).id)
      end

      it "rejects a missed-month decision, or one from another run, as the slot decision in the model" do
        line.decision = decision_on(period, decision: "take_missed_month",
          covers: [ { "employee_loan_id" => loan.id, "month" => "2024-01-01" } ])
        expect(errors_for(line, :decision)).to include("must be a payday decision, not a missed-month decision")
        line.decision = decision_on(other_run)
        expect(errors_for(line, :decision)).to include("must be on the same payroll run")
      end

      it "rejects another switch, another company's activation, run, paycheck or pay schedule in the model" do
        other_switch = CompanyModuleSwitch.create!(company: company, key: "hr.checklists", turned_on_at: Time.current,
          turned_on_by: actor)
        foreign_activation, foreign_schedule = TenantScope.as_system(reason: "Cross-company spec") do
          [ schedule_activation!(other_company, create(:user, company: other_company)),
            create(:company_pay_schedule, company: other_company, effective_on: Date.new(2024, 1, 1)) ]
        end
        other_item = create(:payroll_item, company: company, employee: employee, pay_period: other_run)
        coworker_item = create(:payroll_item, company: company, employee: create(:employee, company: company), pay_period: period)

        expect(line).to be_valid
        expect(errors_for(line.tap { |record| record.switch_activation = other_switch }, :switch_activation)).to be_present
        expect(errors_for(line.tap { |record| record.switch_activation = foreign_activation }, :switch_activation)).to be_present
        line.switch_activation = activation
        expect(errors_for(line.tap { |record| record.payroll_item = other_item }, :payroll_item))
          .to include("must be on the same payroll run")
        expect(errors_for(line.tap { |record| record.payroll_item = coworker_item }, :payroll_item))
          .to include("must be the loan's employee's paycheck")
        line.payroll_item = item
        expect(errors_for(line.tap { |record| record.company_pay_schedule = foreign_schedule }, :company_pay_schedule))
          .to include("must be this client's pay schedule")
        line.company_pay_schedule = create(:company_pay_schedule, company: company, effective_on: Date.new(2024, 1, 1))
        expect(line).to be_valid
      end

      it "rejects another company's pay schedule at the database" do
        foreign_schedule = TenantScope.as_system(reason: "Cross-company spec") do
          create(:company_pay_schedule, company: other_company, effective_on: Date.new(2024, 1, 1))
        end
        sql_error("fk_loan_schedule_lines_pay_schedule") { line.update_columns(company_pay_schedule_id: foreign_schedule.id) }
        line.update_columns(company_pay_schedule_id: create(:company_pay_schedule, company: company, effective_on: Date.new(2024, 1, 1)).id)
      end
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
