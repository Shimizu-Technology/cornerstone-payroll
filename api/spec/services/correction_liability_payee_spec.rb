# frozen_string_literal: true

require "rails_helper"

# p2.33: a correction changes what the original paycheck owes, so its
# liability rows go to the payee the original was posted to.
RSpec.describe "Corrective paycheck liability payee" do
  include_context "corrective payroll ledger fixtures"

  def rows_for(item, category)
    PayrollLiabilityEntry.where(payroll_item_id: item.id, category: category)
  end

  def payees(category)
    company.payroll_liability_entries.where(category: category).group(:authority).sum(:amount).transform_values(&:to_d)
      .reject { |_, amount| amount.zero? }
  end

  context "with an itemized garnishment deduction" do
    let!(:garnishment) { add_deduction(category: "post_tax", sub_category: "garnishment") }

    it "reduces the original payee's garnishment after the deduction type is renamed" do
      original = original!
      expect(rows_for(original, "garnishment").sole).to have_attributes(authority: "Synthetic post_tax garnishment", amount: 45)
      garnishment.update!(name: "Second County Court")

      first = issue(hours_worked: 55)
      expect(rows_for(first, "garnishment").sole).to have_attributes(authority: "Synthetic post_tax garnishment", amount: -3.75)
      second = issue(hours_worked: 50)
      expect(rows_for(second, "garnishment").sole).to have_attributes(authority: "Synthetic post_tax garnishment", amount: -3.75)
      expect(payees("garnishment")).to eq("Synthetic post_tax garnishment" => "37.5".to_d)
    end

    it "holds a correction, preview and issue alike, when nothing saved shows the original's payee" do
      original = original!(post_liabilities: false)
      expect(PayrollLiabilityEntry.where(payroll_item_id: original.id)).to be_empty
      garnishment.update!(name: "Second County Court")
      held = "Synthetic post_tax garnishment: the original paycheck has no saved record of who this was paid to, so this " \
        "correction can't tell which payee to credit. It needs a review by your firm's admin before it can be issued."
      [ -> { preview(hours_worked: 55) }, -> { issue(hours_worked: 55) } ].each do |attempt|
        expect(&attempt).to raise_error(IssueCorrectivePaycheckService::MissingHistoricalContextError) { |error| expect(error.message).to include(held) }
      end
      expect(period.supplemental_pay_periods).to be_empty
    end

    it "keeps using the current name when nothing changed, and after an earlier correction is voided" do
      original!
      first = issue(hours_worked: 55)
      expect(rows_for(first, "garnishment").sole.authority).to eq("Synthetic post_tax garnishment")
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: first.pay_period, actor: actor, reason: "Reverse the first correction", acknowledge_later_runs: true)
      garnishment.update!(name: "Second County Court")
      second = issue(hours_worked: 50)
      expect(rows_for(second, "garnishment").sole).to have_attributes(authority: "Synthetic post_tax garnishment", amount: -7.5)
      expect(payees("garnishment")).to eq("Synthetic post_tax garnishment" => "37.5".to_d)
    end
  end

  it "rebuilds an ordinary payroll's rows unchanged when its pay date is fixed" do
    original!
    rows = ->(posting) { posting.entries.order(:component_key).map { |entry| entry.slice(:payroll_item_id, :component_key, :category, :authority, :amount) } }
    commit = period.payroll_liability_postings.find_by!(posting_type: "commit")
    PayPeriodPayDateCorrectionService.call(pay_period: period.reload, new_pay_date: period.pay_date + 1, reason: "Pay date typo", actor: actor)
    expect(rows.call(period.payroll_liability_postings.find_by!(posting_type: "replacement"))).to eq(rows.call(commit))
  end

  context "with a garnishment payroll field" do
    let!(:field) do
      PayrollFieldDefinition.create!(company: company, name: "Synthetic wage order", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "garnishment", amount_type: "percentage", default_percentage: 5,
        payee_name: "First County Court", active: true).tap do |definition|
        employee.employee_payroll_fields.create!(payroll_field_definition: definition, active: true)
      end
    end

    it "reduces the original payee's amount after the field's payee changes" do
      original = original!
      expect(rows_for(original, "garnishment").sole).to have_attributes(authority: "First County Court", amount: 45)
      field.update!(payee_name: "Second County Court")

      correction = issue(hours_worked: 55)
      expect(rows_for(correction, "garnishment").sole).to have_attributes(authority: "First County Court", amount: -3.75)
      expect(payees("garnishment")).to eq("First County Court" => "41.25".to_d)
    end

    # p2.33 round 5: a correction follows the money, so it never splits one
    # order between two payees, whatever posting put the money where it is.
    def void!(item)
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: item.pay_period, actor: actor, reason: "Reverse this correction", acknowledge_later_runs: true)
    end

    def fix_pay_date!(pay_period = period)
      PayPeriodPayDateCorrectionService.call(pay_period: pay_period.reload, new_pay_date: pay_period.pay_date + 1, reason: "Pay date typo",
        actor: actor)
    end

    # p2.33 round 6: fixing a pay date changes dates only, so the money stays
    # on the payee it was on, before or after a correction.
    it "keeps a corrected order on its payee through a later pay-date fix, and accepts the next correction" do
      original!
      field.update!(payee_name: "Second County Court")
      issue(hours_worked: 55)
      fix_pay_date!
      expect(payees("garnishment")).to eq("First County Court" => "41.25".to_d)
      second = issue(hours_worked: 50)
      expect(rows_for(second, "garnishment").sole).to have_attributes(authority: "First County Court", amount: -3.75)
      expect(payees("garnishment")).to eq("First County Court" => "37.5".to_d)
    end

    it "keeps the payee through a pay-date fix before a correction, and the void puts it back" do
      original!
      field.update!(payee_name: "Second County Court")
      fix_pay_date!
      expect(payees("garnishment")).to eq("First County Court" => 45)
      correction = issue(hours_worked: 55)
      expect(payees("garnishment")).to eq("First County Court" => "41.25".to_d)
      void!(correction)
      expect(payees("garnishment")).to eq("First County Court" => 45)
    end

    it "keeps the generic payee a blank payee posted to after a payee is filled in" do
      field.update!(payee_name: nil)
      original!
      generic = payees("garnishment").keys.sole
      field.update!(payee_name: "First County Court")
      issue(hours_worked: 55)
      expect(payees("garnishment")).to eq(generic => "41.25".to_d)
    end

    { "backfilled" => -> { PayrollLiabilityBackfillService.new(company: company, actor: actor).call(confirm: true) },
      "first posted an hour after its commit" => lambda {
        period.update_columns(committed_at: 1.hour.ago)
        PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)
      } }
      .each do |how, post_later|
      it "credits the payee the money was #{how} to" do
        original!(post_liabilities: false)
        field.update!(payee_name: "Second County Court")
        instance_exec(&post_later)
        issue(hours_worked: 55)
        expect(payees("garnishment")).to eq("Second County Court" => "41.25".to_d)
      end
    end

    it "puts every payee back after two corrections are voided" do
      original!
      before = payees("garnishment")
      field.update!(payee_name: "Second County Court")
      first = issue(hours_worked: 55)
      second = issue(hours_worked: 50)
      expect(payees("garnishment")).to eq("First County Court" => "37.5".to_d)
      void!(second)
      void!(first)
      expect(payees("garnishment")).to eq(before)
    end

    it "holds a correction when the order's money is live on two payees" do
      original!
      first = issue(hours_worked: 55)
      # As if a correction saved before this rule credited the new payee.
      rows_for(first, "garnishment").update_all(authority: "Second County Court")
      expect(payees("garnishment")).to eq("First County Court" => 45, "Second County Court" => -3.75)
      expect { issue(hours_worked: 50) }.to raise_error(IssueCorrectivePaycheckService::MissingHistoricalContextError,
        "Synthetic wage order: this order has balances under two payees, so the app can't tell which one to credit. " \
        "It needs a review by your firm's admin before this correction can be issued.")
    end

    it "still reduces the original payee after the field's payee is removed" do
      original!
      field.update!(payee_name: nil)
      correction = issue(hours_worked: 55)
      expect(rows_for(correction, "garnishment").sole).to have_attributes(authority: "First County Court", amount: -3.75)
    end

    it "keeps two fields with the same name on their own payees" do
      own = PayrollFieldDefinition.create!(company: company, owner_employee: employee, name: field.name, kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "garnishment", amount_type: "percentage", default_percentage: 2,
        payee_name: "Second County Court", active: true)
      employee.employee_payroll_fields.create!(payroll_field_definition: own, active: true)
      original = original!
      expect(rows_for(original, "garnishment").pluck(:authority, :amount).sort).to eq([ [ "First County Court", 45 ], [ "Second County Court", 18 ] ])
      field.update!(payee_name: "Third County Court")
      own.update!(payee_name: "Fourth County Court")
      correction = issue(hours_worked: 55)
      expect(rows_for(correction, "garnishment").pluck(:authority, :amount).sort).to eq([ [ "First County Court", -3.75.to_d ], [ "Second County Court", -1.5.to_d ] ])
    end

    it "keeps two orders on one paycheck on their own payees through a pay-date fix" do
      own = PayrollFieldDefinition.create!(company: company, owner_employee: employee, name: "Synthetic support order", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "garnishment", amount_type: "percentage", default_percentage: 2,
        payee_name: "Second County Court", active: true)
      employee.employee_payroll_fields.create!(payroll_field_definition: own, active: true)
      original!
      field.update!(payee_name: "Third County Court")
      own.update!(payee_name: "Fourth County Court")
      fix_pay_date!
      expect(payees("garnishment")).to eq("First County Court" => 45, "Second County Court" => 18)
    end
  end
end
