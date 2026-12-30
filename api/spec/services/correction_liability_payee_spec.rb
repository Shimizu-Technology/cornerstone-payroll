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
  end
end
