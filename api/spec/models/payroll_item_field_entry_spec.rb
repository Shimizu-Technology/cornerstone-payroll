# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollItemFieldEntry, type: :model do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }
  let(:pay_period) { create(:pay_period, company: company) }
  let(:payroll_item) { create(:payroll_item, company: company, employee: employee, pay_period: pay_period) }

  it "validates kind and tax treatment compatibility" do
    entry = described_class.new(
      payroll_item: payroll_item,
      label: "Bad Field",
      kind: "addition",
      tax_treatment: "post_tax_deduction",
      category: "other",
      amount: 10,
      source: "manual"
    )

    expect(entry).not_to be_valid
    expect(entry.errors[:tax_treatment]).to include("does not match field type")
  end

  it "allows compatible employer contribution entries" do
    entry = described_class.new(
      payroll_item: payroll_item,
      label: "Health Contribution",
      kind: "employer_contribution",
      tax_treatment: "employer_contribution",
      category: "benefit",
      amount: 10,
      source: "manual",
      employee_paid: false,
      employer_paid: true
    )

    expect(entry).to be_valid
  end

  it "refuses to save a pre-tax benefit without a legacy field definition" do
    entry = payroll_item.payroll_item_field_entries.build(
      label: "Medical Premium", kind: "deduction", tax_treatment: "pre_tax_deduction",
      category: "insurance", amount: 10, source: "manual"
    )

    expect(entry.save).to be(false)
    expect(entry.errors[:base]).to include(Section125Configuration::MESSAGE)
  end

  it "allows a pre-tax retirement entry without a field definition" do
    entry = payroll_item.payroll_item_field_entries.create!(
      label: "401(k)", kind: "deduction", tax_treatment: "pre_tax_deduction",
      category: "retirement", amount: 10, source: "manual"
    )

    expect(entry).to be_persisted
  end

  it "cannot use a post-tax definition to save a pre-tax benefit" do
    field = create(:payroll_field_definition, company: company, name: "Medical Premium",
      kind: "deduction", tax_treatment: "post_tax_deduction", category: "insurance")
    entry = payroll_item.payroll_item_field_entries.build(
      payroll_field_definition: field, label: field.name, kind: "deduction", tax_treatment: "pre_tax_deduction",
      category: "insurance", amount: 10, source: "manual"
    )

    expect(entry).not_to be_valid
    expect(entry.errors[:base]).to include(Section125Configuration::MESSAGE)
  end
end
