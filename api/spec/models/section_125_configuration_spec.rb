# frozen_string_literal: true

require "rails_helper"

RSpec.describe Section125Configuration do
  let(:company) { create(:company) }

  it "rejects new cafeteria-plan deduction types and pre-tax insurance categories" do
    [ { name: "Section 125 Premium", sub_category: "other" }, { name: "Premium", sub_category: "insurance" } ].each do |attrs|
      type = company.deduction_types.build(category: "pre_tax", **attrs)
      expect(type).not_to be_valid
      expect(type.errors[:base]).to include(described_class::MESSAGE)
    end
  end

  it "blocks unsupported pre-tax categories and benefit labels even under retirement" do
    %w[benefit other loan].each do |category|
      expect(company.deduction_types.build(name: "Unknown deduction", category: "pre_tax", sub_category: category)).not_to be_valid
    end
    [ "healthcare", "health_insurance", "Life", "Cancer", "Aflac", "Premium Only", "125", "Medical", "Dental", "Vision", "FSA", "HSA" ].each do |name|
      expect(company.deduction_types.build(name: name, category: "pre_tax", sub_category: "retirement")).not_to be_valid
    end
  end

  it "preserves post-tax benefits and traditional retirement and refuses pre-tax conversion" do
    type = company.deduction_types.create!(name: "Cafeteria Plan", category: "post_tax")
    expect(type.update(category: "pre_tax")).to be(false)
    expect(company.deduction_types.create!(name: "401(k)", sub_category: "retirement", category: "pre_tax")).to be_persisted
  end

  it "preserves an existing definition and prevents it from being re-enabled or newly assigned" do
    field = persist_legacy_configuration(PayrollFieldDefinition, company: company, name: "Cafeteria Premium",
      kind: "deduction", tax_treatment: "pre_tax_deduction", active: true)
    employee = create(:employee, company: company)
    expect(field.update(default_amount: 25)).to be(true)
    expect(field.update(active: false)).to be(true)
    expect(field.update(active: true)).to be(false)

    assignment = employee.employee_payroll_fields.build(payroll_field_definition: field.reload)
    expect(assignment).not_to be_valid
    expect(assignment.errors[:base]).to include(described_class::MESSAGE)
  end

  it "refuses custom fields that configure pre-tax health benefits at creation" do
    field = company.payroll_field_definitions.build(name: "Medical Premium", kind: "deduction", tax_treatment: "pre_tax_deduction")
    expect(field).not_to be_valid
    expect(field.errors[:base]).to include(described_class::MESSAGE)
  end
end
