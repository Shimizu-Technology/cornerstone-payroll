# frozen_string_literal: true

require "rails_helper"

# From the #1607 money check: a payroll from before tax tracking (ending
# before June 30, 2026) made its federal income tax check with no link to
# Taxes owed. Posting its taxes later, by the backfill or a corrected pay
# date, showed that tax as owed again. Now the existing check is linked when
# payee, amount and payroll match exactly; otherwise nothing is posted and the
# backfill names the check, while a corrected pay date still goes through. No check is ever made, voided or changed.
RSpec.describe PayrollLiabilityOldFitCheckLink do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, organization: company.organization) }
  let(:department) { create(:department, company: company) }
  let(:employee) { create(:employee, company: company, department: department) }
  let(:period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 19))
  end
  let!(:item) do
    create(:payroll_item, pay_period: period, employee: employee, company: company,
      withholding_tax: 100, social_security_tax: 50, employer_social_security_tax: 50)
  end

  def fit_check(**attributes)
    create(:non_employee_check, company: company, pay_period: period, payment_period_type: "pay_period",
      payable_to: "Treasurer of Guam", amount: 100, check_type: "tax_deposit",
      auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit], payment_date: period.pay_date,
      check_number: "4101", **attributes)
  end

  def backfill
    PayrollLiabilityBackfillService.new(company: company, through_date: Date.new(2026, 12, 31)).call(confirm: true)
  end

  def fit_entries
    PayrollLiabilityEntry.joins(:payroll_liability_posting)
      .merge(PayrollLiabilityPosting.source_postings.where(pay_period_id: period.id)
        .where.not(id: PayrollLiabilityPosting.reversals.select(:source_posting_id)))
      .where(category: "guam_income_tax_withheld")
  end

  def catch_up!(check)
    preview = CheckCatchUpPreview.create!(company: company, created_by: actor, rows: [], cutoff: PayrollBusinessClock.today)
    CheckCatchUp.create!(company: company, preview: preview, non_employee_check: check, recorded_by: actor,
      confirmed_by: "staff", note: "Reviewed", assumed_date: preview.cutoff, recorded_digest: "snapshot")
  end

  def refusal(check_words)
    "Taxes for the payroll ending 06/14/2026 weren't posted: #{check_words}. " \
      "Look at the check on the Payments & check register. If it paid this tax, leave this payroll off Taxes owed; if it's wrong, fix it and post again."
  end

  describe "the backfill" do
    it "links the payroll's paid federal income tax check, so the tax isn't owed again, and leaves the check as it was" do
      check = fit_check(printed_at: Time.current, paid_at: Time.current, paid_by: actor)
      before = check.reload.attributes

      result = backfill

      expect(result).to include(posted_pay_period_ids: [ period.id ], errors: [])
      expect(check.payroll_liability_check_allocations.sum(:amount)).to eq(100)
      expect(check.payroll_liability_check_allocations.pluck(:payroll_liability_entry_id)).to match_array(fit_entries.ids)
      expect(check.reload.attributes).to eq(before)
      expect(NonEmployeeCheck.count).to eq(1)
    end

    it "links an unpaid check and a lost-check replacement the same way" do
      fit_check(voided: true, voided_at: Time.current, check_number: "4100")
      replacement = fit_check

      expect(backfill).to include(errors: [])
      expect(replacement.payroll_liability_check_allocations.sum(:amount)).to eq(100)
    end

    it "refuses to post when the amount differs, naming the check, and changes nothing" do
      check = fit_check(amount: 90)
      before = check.reload.attributes

      result = backfill

      expect(result[:posted_pay_period_ids]).to be_empty
      expect(result[:errors].sole[:error]).to eq("PayrollLiabilityOldFitCheckLink::Refused: " +
        refusal("its federal income tax check (check 4101 for $90.00) doesn't match the $100.00 withheld"))
      expect(period.payroll_liability_postings).to be_empty
      expect(PayrollLiabilityCheckAllocation.count).to eq(0)
      expect(check.reload.attributes).to eq(before)
    end

    it "refuses two checks and a check made out to another payee" do
      first = fit_check
      second = fit_check(check_number: nil, amount: 25, auto_generated_type: nil)
      expect(backfill[:errors].sole[:error]).to include(
        "it has 2 federal income tax checks (check 4101 for $100.00; the check with no number yet for $25.00), and only one can be linked")

      second.update_columns(voided: true)
      first.update_columns(payable_to: "Guam DRT")
      expect(backfill[:errors].sole[:error]).to include("is made out to Guam DRT, not Treasurer of Guam")
      expect(period.payroll_liability_postings).to be_empty
    end

    it "refuses a check a catch-up marked paid, which a link would stop from being undone" do
      check = fit_check(printed_at: Time.current, paid_at: Time.current, paid_by: actor)
      catch_up!(check)

      expect(backfill[:errors].sole[:error]).to end_with(refusal("its federal income tax check (check 4101 for $100.00) was marked paid in a catch-up"))
      expect(period.payroll_liability_postings).to be_empty
      expect(PayrollLiabilityCheckAllocation.count).to eq(0)
    end

    it "matches the payee whatever the spacing" do
      check = fit_check(auto_generated_type: nil, payable_to: "\tTreasurer  of  Guam\n")

      expect(backfill).to include(errors: [])
      expect(check.payroll_liability_check_allocations.sum(:amount)).to eq(100)
    end

    it "covers payrolls that ended June 29, 2026 and not June 30" do
      [ Date.new(2026, 6, 29), Date.new(2026, 6, 30) ].each_with_index do |end_date, index|
        other = create(:pay_period, :committed, company: company, start_date: end_date - 13, end_date: end_date, pay_date: end_date + 5)
        create(:payroll_item, pay_period: other, employee: employee, company: company, withholding_tax: 100)
        check = create(:non_employee_check, company: company, pay_period: other, payment_period_type: "pay_period",
          payable_to: "Treasurer of Guam", amount: 100, check_type: "tax_deposit", check_number: "420#{index}",
          auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit])
        expect(described_class.old_payroll?(other)).to be(index.zero?)
        PayrollLiabilityPostingService.post!(pay_period: other, actor: actor, posting_type: "historical_backfill",
          idempotency_key: "spec:#{other.id}", link_old_fit_check: true)
        expect(check.payroll_liability_check_allocations.sum(:amount)).to eq(index.zero? ? 100 : 0)
      end
    end

    it "never adds a second link to a paid check that already has one" do
      check = fit_check(printed_at: Time.current, paid_at: Time.current, paid_by: actor)
      backfill

      expect do
        PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: check.reload, entry_ids: fit_entries.ids, linking_old_payment: true)
      end.to raise_error(PayrollLiabilityCheckAllocationService::Error)
      expect(check.payroll_liability_check_allocations.sum(:amount)).to eq(100)
    end

    it "posts as before when the payroll has no federal income tax check, or ended after tax tracking began" do
      other = create(:non_employee_check, company: company, pay_period: period, payment_period_type: "pay_period",
        payable_to: "United States Treasury", amount: 100, check_type: "tax_deposit")
      later = create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 6, 29), end_date: Date.new(2026, 7, 12), pay_date: Date.new(2026, 7, 17))
      create(:payroll_item, pay_period: later, employee: employee, company: company, withholding_tax: 100)
      later_check = create(:non_employee_check, company: company, pay_period: later, payment_period_type: "pay_period",
        payable_to: "Treasurer of Guam", amount: 100, check_type: "tax_deposit",
        auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit])

      expect(backfill).to include(posted_pay_period_ids: [ period.id, later.id ], errors: [])
      expect(PayrollLiabilityCheckAllocation.where(non_employee_check_id: [ other.id, later_check.id ])).to be_empty
    end
  end

  describe "a corrected pay date" do
    def correct!
      PayPeriodPayDateCorrectionService.call(pay_period: period, new_pay_date: Date.new(2026, 6, 20),
        reason: "Clerical error", actor: actor)
    end

    it "links the check to the moved tax" do
      check = fit_check(printed_at: Time.current, paid_at: Time.current, paid_by: actor)

      correct!

      replacement = period.payroll_liability_postings.find_by!(posting_type: "replacement")
      expect(check.payroll_liability_check_allocations.map(&:payroll_liability_entry).map(&:payroll_liability_posting_id).uniq)
        .to eq([ replacement.id ])
      expect(check.payroll_liability_check_allocations.sum(:amount)).to eq(100)
    end

    # A paid check can't be edited, so refusing would leave the wrong date for good.
    it "still goes through when the check doesn't match, and keeps the payroll off Taxes owed" do
      check = fit_check(amount: 99.99, printed_at: Time.current, paid_at: Time.current, paid_by: actor)

      correct!

      expect(period.reload.pay_date).to eq(Date.new(2026, 6, 20))
      expect(period.payroll_liability_postings).to be_empty
      expect(PayrollLiabilityCheckAllocation.count).to eq(0)
      expect(check.reload).to have_attributes(amount: 99.99, voided: false)
      expect(check.paid_at).to be_present
    end

    it "still goes through when a catch-up marked the check paid, and the catch-up stays" do
      catch_up = catch_up!(fit_check(printed_at: Time.current, paid_at: Time.current, paid_by: actor))

      correct!

      expect(period.reload.pay_date).to eq(Date.new(2026, 6, 20))
      expect(period.payroll_liability_postings).to be_empty
      expect(CheckCatchUp.current).to include(catch_up)
    end

    it "moves taxes that were already posted to the new date, as they stood, when the check doesn't match" do
      PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)
      fit_check(amount: 90)

      correct!

      open = period.payroll_liability_postings.source_postings.where.not(id: PayrollLiabilityPosting.reversals.select(:source_posting_id))
      expect(open.sole).to have_attributes(posting_type: "replacement", liability_date: Date.new(2026, 6, 20))
      expect(fit_entries.sum(:amount)).to eq(100)
      expect(period.payroll_liability_postings.reversals.count).to eq(1)
      expect(PayrollLiabilityCheckAllocation.count).to eq(0)
    end
  end
end
