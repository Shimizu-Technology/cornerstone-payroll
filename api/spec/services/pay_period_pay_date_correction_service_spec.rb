# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayPeriodPayDateCorrectionService do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, organization: company.organization) }
  let(:department) { create(:department, company: company) }
  let(:employee) { create(:employee, company: company, department: department) }
  let(:pay_period) do
    create(:pay_period, :committed,
      company: company,
      start_date: Date.new(2026, 6, 1),
      end_date: Date.new(2026, 6, 14),
      pay_date: Date.new(2026, 6, 19))
  end
  let!(:payroll_item) do
    create(:payroll_item,
      pay_period: pay_period,
      employee: employee,
      company: company,
      withholding_tax: 100,
      social_security_tax: 50,
      employer_social_security_tax: 50)
  end

  it "moves the active liability to the corrected pay date without changing payroll dollars" do
    original = PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: actor)
    before_values = payroll_item.attributes.slice(
      "gross_pay", "net_pay", "withholding_tax", "social_security_tax", "employer_social_security_tax"
    )

    result = described_class.call(
      pay_period: pay_period,
      new_pay_date: Date.new(2026, 7, 3),
      reason: "Correct quarter-ending pay date",
      actor: actor
    )

    expect(result.noop).to be(false)
    expect(original.reload.reversal_posting).to be_present
    replacement = pay_period.payroll_liability_postings.find_by!(posting_type: "replacement")
    expect(replacement.liability_date).to eq(Date.new(2026, 7, 3))
    expect(replacement.entries.sum(:amount)).to eq(original.entries.sum(:amount))
    expect(payroll_item.reload.attributes.slice(*before_values.keys)).to eq(before_values)
  end

  it "moves only active unpaid checks and preserves the caught-up date and reversal digest" do
    old_date = pay_period.pay_date
    new_date = old_date + 1
    attrs = { company:, pay_period:, payment_date: old_date }
    unpaid = create(:non_employee_check, **attrs)
    paid = create(:non_employee_check, **attrs, printed_at: Time.current, paid_at: Time.current, paid_by: actor)
    voided = create(:non_employee_check, **attrs, voided: true)
    caught = create(:non_employee_check, **attrs)
    workflow = CheckCatchUps::Workflow.new(company:, actor:)
    draft = workflow.preview!(cutoff: PayrollBusinessClock.today)
    preview = workflow.save!(preview_id: draft.id, selections: [ { id: caught.id, assumed_date: old_date } ])
    record = workflow.execute!(preview_id: preview.id, confirmed_by: "staff", note: "Paper log").sole

    result = described_class.call(pay_period:, new_pay_date: new_date, reason: "Clerical error", actor:)
    expect(result.non_employee_checks_updated).to eq(1)
    expect(unpaid.reload.payment_date).to eq(new_date)
    expect([ paid, voided, caught ].map { |check| check.reload.payment_date }).to all(eq(old_date))
    expect(CheckCatchUps::Selection.digest(caught)).to eq(record.recorded_digest)
    workflow.reverse!(id: record.id, reason: "Wrong check")
    expect(caught.reload.paid_at).to be_nil
  end

  it "does not touch liability history for a no-op correction" do
    PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: actor)

    expect {
      described_class.call(
        pay_period: pay_period,
        new_pay_date: pay_period.pay_date,
        reason: "Confirm date",
        actor: actor
      )
    }.not_to change(PayrollLiabilityPosting, :count)
  end

  it "requires linked liability payments to be voided before restating the journal" do
    posting = PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: actor)
    entries = posting.entries.where(authority: PayrollLiabilityPostingService::GUAM_DRT)
    payment = create(:non_employee_check, company: company, pay_period: pay_period,
      payment_period_type: "pay_period", amount: entries.sum(:amount), payable_to: "Treasurer of Guam",
      check_type: "tax_deposit")
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: payment, entry_ids: entries.pluck(:id))

    expect {
      described_class.call(
        pay_period: pay_period,
        new_pay_date: Date.new(2026, 7, 3),
        reason: "Correct quarter-ending pay date",
        actor: actor
      )
    }.to raise_error(described_class::Error, /linked liability payment/)

    expect(pay_period.reload.pay_date).to eq(Date.new(2026, 6, 19))
    expect(posting.reload.reversal_posting).to be_nil
  end
end
