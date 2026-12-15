# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutChecklists::FulfillmentStepDefaultsResolver do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }

  def step(result, key)
    result.find { |row| row["step_key"] == key }
  end

  it "falls back to the platform defaults for every core step when nothing is stored" do
    result = described_class.call(company)

    expect(result.pluck("step_key")).to eq(CloseoutChecklists::Catalog::CORE_STEP_KEYS)
    expect(step(result, "drop_tax_checks")).to eq(
      "step_key" => "drop_tax_checks", "enabled" => true, "due_offset_days_from_payday" => 1,
      "proof_required" => true, "default_assignee_id" => nil, "source" => "platform"
    )
    expect(result.pluck("source").uniq).to eq([ "platform" ])
  end

  it "applies organization defaults over the platform, setting by setting, when no company row exists" do
    OrganizationFulfillmentStepDefault.create!(organization: organization, core_step_defaults: {
      "prep_tax_checks" => { "due_offset_days_from_payday" => -2 },
      "deliver_payroll_checks" => { "enabled" => false, "proof_required" => false }
    })

    result = described_class.call(company)

    expect(step(result, "prep_tax_checks")).to include("enabled" => true, "due_offset_days_from_payday" => -2,
      "proof_required" => false, "source" => "organization")
    expect(step(result, "deliver_payroll_checks")).to include("enabled" => false, "due_offset_days_from_payday" => 0,
      "proof_required" => false, "source" => "organization")
    expect(step(result, "drop_tax_checks")).to include("source" => "platform")
  end

  it "lets a company step row win as a whole over the organization default for that step only" do
    assignee = create(:user, organization: organization, company: company, role: :accountant)
    OrganizationFulfillmentStepDefault.create!(organization: organization, core_step_defaults: {
      "prep_tax_checks" => { "enabled" => false, "due_offset_days_from_payday" => 5 },
      "drop_tax_checks" => { "due_offset_days_from_payday" => 3 }
    })
    company_rows = {
      prep_tax_checks: { enabled: true, due_offset_days_from_payday: 0, proof_required: true, default_assignee_id: assignee.id }
    }

    result = described_class.call(company, company_defaults: company_rows)

    expect(step(result, "prep_tax_checks")).to eq(
      "step_key" => "prep_tax_checks", "enabled" => true, "due_offset_days_from_payday" => 0,
      "proof_required" => true, "default_assignee_id" => assignee.id, "source" => "company"
    )
    expect(step(result, "drop_tax_checks")).to include("due_offset_days_from_payday" => 3, "source" => "organization")
  end

  it "accepts company rows as records and fills unset company settings from the platform" do
    row = Struct.new(:attributes).new({ "step_key" => "drop_tax_checks", "enabled" => false, "default_assignee_id" => nil })

    resolved = described_class.new(company, company_defaults: { "drop_tax_checks" => row }).resolve("drop_tax_checks")

    expect(resolved).to include("enabled" => false, "due_offset_days_from_payday" => 1, "proof_required" => true, "source" => "company")
  end

  it "reads the company's CompanyFulfillmentStepDefault rows when none are passed in" do
    expect(described_class.call(company).pluck("source").uniq).to eq([ "platform" ])

    CompanyFulfillmentStepDefault.create!(company: company, step_key: "prep_payroll_checks", enabled: false,
      due_offset_days_from_payday: 2, proof_required: true)

    expect(step(described_class.call(company), "prep_payroll_checks")).to include("enabled" => false,
      "due_offset_days_from_payday" => 2, "proof_required" => true, "default_assignee_id" => nil, "source" => "company")
  end

  it "refuses unknown step keys" do
    expect { described_class.new(company).resolve("mail_w2s") }.to raise_error(ArgumentError, /Unknown core step/)
  end
end
