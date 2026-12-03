# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Check reconciliation event insert guard" do
  include EnforcedRlsHelpers

  let(:connection) { ApplicationRecord.connection }
  let(:company) { create(:company) }
  let(:actor) { create(:user, company:, organization: company.organization, role: "accountant") }
  let(:period) { create(:pay_period, :committed, company:) }
  let(:employee) { create(:employee, company:) }
  let(:item) { create(:payroll_item, :with_check, company:, pay_period: period, employee:, check_number: "8100", net_pay: 925) }
  let(:today) { PayrollBusinessClock.today }
  let(:issued_on) { today - 2 }

  def deliver_check
    item.check_events.create!(user: actor, event_type: "delivered", check_number: item.check_number, effective_on: issued_on)
  end

  def insert_event(**overrides)
    # insert_all! issues SQL directly and bypasses application validations.
    CheckReconciliationEvent.insert_all!([ {
      company_id: company.id, pay_period_id: period.id, payroll_item_id: item.id,
      recorded_by_id: actor.id, event_type: "cleared", check_number: item.check_number,
      amount: item.net_pay, effective_on: today - 1, evidence_type: "bank_statement",
      evidence_reference: "Bank statement page 3", idempotency_key: SecureRandom.uuid
    }.merge(overrides) ])
  end

  def expect_rejection(message, **overrides)
    expect {
      ApplicationRecord.transaction(requires_new: true) { insert_event(**overrides) }
    }.to raise_error(ActiveRecord::StatementInvalid, message) do |error|
      expect(error.cause).to be_a(PG::CheckViolation)
    end
  end

  it "accepts clearing, reversal and replacement in service order" do
    deliver_check

    expect {
      insert_event
      insert_event(event_type: "clearing_reversed", effective_on: today, reason: "Bank corrected the statement")
      insert_event(event_type: "replacement_required", effective_on: today, reason: "Check was lost in transit")
    }.to change(CheckReconciliationEvent, :count).by(3)
  end

  it "rejects a source from another company" do
    deliver_check
    expect_rejection(/source must belong to the company/, company_id: create(:company).id)
  end

  it "rejects an item from another pay period" do
    deliver_check
    expect_rejection(/pay period must match/, pay_period_id: create(:pay_period, company:).id)
  end

  it "rejects an actor outside the company's organization" do
    deliver_check
    expect_rejection(/recorder must belong to the company/, recorded_by_id: create(:user, company: create(:company)).id)
  end

  it "rejects a stale check number" do
    deliver_check
    expect_rejection(/check number must match/, check_number: "08100")
  end

  it "rejects an amount that differs from the source" do
    deliver_check
    expect_rejection(/amount must match/, amount: item.net_pay - 1)
  end

  it "requires both clearing evidence fields" do
    deliver_check
    expect_rejection(/clearing evidence source/, evidence_type: nil)
    expect_rejection(/clearing evidence reference/, evidence_reference: " \t\n\u00a0")
  end

  it "rejects clearing before delivery, reversal before clearing, and a duplicate clearing" do
    item
    expect_rejection(/only an issued check can be marked cleared/)
    deliver_check
    expect_rejection(/only a cleared check can have clearing reversed/, event_type: "clearing_reversed", reason: "Bank corrected the statement")
    insert_event
    expect_rejection(/only an issued check can be marked cleared/)
  end

  it "rejects a short replacement reason after trimming" do
    deliver_check
    expect_rejection(/reason must be at least 10 characters/, event_type: "replacement_required", reason: " \tToo short\n ")
  end

  it "rejects reasons made entirely of Unicode whitespace" do
    deliver_check
    reason = "\u00a0" * 10
    expect_rejection(/reason must be at least 10 characters/, event_type: "replacement_required", reason:)

    insert_event
    expect_rejection(/reason must be at least 10 characters/, event_type: "clearing_reversed", reason:)
  end

  it "counts Unicode whitespace toward the stripped length of a nonblank reason" do
    deliver_check
    reason = "Lost" + "\u00a0" * 6

    expect {
      insert_event(event_type: "replacement_required", reason:)
    }.to change(CheckReconciliationEvent, :count).by(1)
  end

  it "rejects future or nonfinite dates and clearing before issue" do
    deliver_check
    expect_rejection(/effective date cannot be in the future/, effective_on: today + 1)
    expect_rejection(/effective date must be finite/, effective_on: Arel.sql("'-infinity'::date"))
    expect_rejection(/effective date cannot be before the issue date/, effective_on: issued_on - 1)
  end

  it "rejects reversal before the most recently recorded clearing date" do
    deliver_check
    insert_event
    expect_rejection(/correction date cannot be before the cleared date/,
      event_type: "clearing_reversed", effective_on: issued_on, reason: "Bank corrected the statement")
  end

  it "requires payment of a non-employee paper check and accepts its NULL pay period" do
    check = create(:non_employee_check, :with_check_number, company:, payment_date: issued_on)
    source = { payroll_item_id: nil, non_employee_check_id: check.id, pay_period_id: nil,
      check_number: check.check_number, amount: check.amount }

    expect_rejection(/only an issued check can be marked cleared/, **source)
    check.mark_printed!
    check.mark_paid!(actor:, payment_date: issued_on.iso8601)
    expect_rejection(/effective date cannot be before the issue date/, **source, effective_on: issued_on - 1)
    expect { insert_event(**source) }.to change(CheckReconciliationEvent, :count).by(1)
  end

  it "rejects non-employee electronic payments" do
    check = create(:non_employee_check, :with_check_number, company:, payment_method: "eftps")

    expect_rejection(/only paper checks can be reconciled/, payroll_item_id: nil, non_employee_check_id: check.id,
      pay_period_id: nil, check_number: check.check_number, amount: check.amount)
  end

  it "rejects a payroll check in a voided pay period even if it was delivered" do
    deliver_check
    period.update_columns(correction_status: "voided")
    expect_rejection(/only an issued check can be marked cleared/)
  end

  it "rejects blank or oversized idempotency keys" do
    deliver_check
    expect_rejection(/idempotency key/, idempotency_key: " \t")
    expect_rejection(/idempotency key/, idempotency_key: "x" * 101)
  end

  it "accepts the service writer under the enforced runtime role", :rls do
    payment = TenantScope.with_company(company.id) do
      deliver_check
      create(:non_employee_check, :with_check_number, company:, payment_date: issued_on).tap do |check|
        check.mark_printed!
        check.mark_paid!(actor:, payment_date: issued_on.iso8601)
      end
    end
    connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
    enforce_as_runtime_role!

    TenantScope.with_company(company.id) do
      record = lambda do |**attributes|
        CheckReconciliationEventService.new(company:, actor:, attributes: {
          effective_on: today.iso8601, idempotency_key: SecureRandom.uuid, **attributes
        }).call
      end
      payroll_source = { source_type: "payroll_item", source_id: item.id }
      clearing_evidence = { evidence_type: "bank_portal", evidence_reference: "Synthetic bank evidence" }

      expect {
        record.call(**payroll_source, event_type: "cleared", **clearing_evidence)
        record.call(**payroll_source, event_type: "clearing_reversed", reason: "Bank corrected the statement")
        record.call(**payroll_source, event_type: "replacement_required", reason: "Check was lost in transit")
        record.call(source_type: "non_employee_check", source_id: payment.id, event_type: "cleared", **clearing_evidence)
      }.to change(CheckReconciliationEvent, :count).by(4)
    end
  end
end
