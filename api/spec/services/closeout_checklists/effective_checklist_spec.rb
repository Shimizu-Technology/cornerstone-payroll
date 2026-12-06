# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutChecklists::EffectiveChecklist do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:assignee) { create(:user, organization: organization, company: company, role: :admin) }

  def template(key, **overrides)
    { "item_key" => key, "label" => key.humanize, "category" => "tax_remittance", "default_enabled" => true,
      "auto_check_signal" => "none", "proof_required" => false }.merge(overrides.stringify_keys)
  end

  def override(key, source:, **attributes)
    CompanyChecklistItemOverride.create!(company: company, organization: organization, item_key: key, source: source, **attributes)
  end

  let!(:defaults) do
    OrganizationFulfillmentStepDefault.create!(organization: organization, custom_item_templates: [
      template("federal_deposit", auto_check_signal: "eftps_recorded", proof_required: true),
      template("retirement_remittance", category: "benefits_remittance", default_enabled: false)
    ])
  end

  it "inherits firm templates, applies firm overrides by key, and appends company items" do
    override("retirement_remittance", source: "firm_override", enabled: true, label: "401(k) remittance",
      due_offset_days_from_payday: 2, default_assignee: assignee)
    override("company_child_support", source: "company_custom", label: "Child support remittance",
      category: "garnishment_remittance", proof_required: true)

    items = described_class.for(company)

    expect(items.pluck("item_key")).to eq(%w[federal_deposit retirement_remittance company_child_support])
    expect(items[0]).to include("source" => "firm_default", "enabled" => true, "auto_check_signal" => "eftps_recorded",
      "proof_required" => true, "override_id" => nil)
    expect(items[1]).to include("source" => "firm_override", "enabled" => true, "label" => "401(k) remittance",
      "category" => "benefits_remittance", "due_offset_days_from_payday" => 2, "default_assignee_id" => assignee.id)
    expect(items[2]).to include("source" => "company_custom", "label" => "Child support remittance",
      "auto_check_signal" => "none", "proof_required" => true, "firm_template" => nil, "position" => 2)
  end

  it "never lets a company item shadow a firm template added later" do
    override("company_child_support", source: "company_custom", label: "Child support", category: "garnishment_remittance")

    defaults.update!(custom_item_templates: defaults.custom_item_templates + [ template("child_support", category: "garnishment_remittance") ])
    items = described_class.for(company)

    expect(items.pluck("item_key", "source")).to eq([
      %w[federal_deposit firm_default], %w[retirement_remittance firm_default],
      %w[child_support firm_default], %w[company_child_support company_custom]
    ])
  end

  it "ignores overrides for templates the firm removed" do
    override("retirement_remittance", source: "firm_override", enabled: true)
    defaults.update!(custom_item_templates: [ defaults.custom_item_templates.first ])

    expect(described_class.for(company).pluck("item_key")).to eq(%w[federal_deposit])
  end

  describe "key namespaces and validation" do
    it "keeps company keys under company_ and firm keys outside it" do
      expect { override("child_support", source: "company_custom", label: "Child support", category: "other") }
        .to raise_error(ActiveRecord::RecordInvalid, /must start with company_/)
      expect { override("company_federal", source: "firm_override") }
        .to raise_error(ActiveRecord::RecordInvalid, /can't start with company_/)
      expect do
        CompanyChecklistItemOverride.insert_all!([ { company_id: company.id, organization_id: organization.id, item_key: "child_support",
          source: "company_custom", label: "x", category: "other" } ])
      end.to raise_error(ActiveRecord::StatementInvalid, /key_namespace_check/)

      defaults.custom_item_templates = [ template("company_bonus") ]
      expect(defaults).not_to be_valid
      expect(defaults.errors.full_messages.join).to include("kept for company items")
    end

    it "refuses an assignee from another organization or without access to the company" do
      other_company = create(:company)
      outsider = create(:user, organization: other_company.organization, company: other_company, role: :admin)
      expect { override("retirement_remittance", source: "firm_override", default_assignee: outsider) }
        .to raise_error(ActiveRecord::RecordInvalid, /active staff member/)
      client = create(:user, organization: organization, company: company, role: :client)
      expect { override("retirement_remittance", source: "firm_override", default_assignee: client) }
        .to raise_error(ActiveRecord::RecordInvalid, /active staff member/)
    end

    it "validates PayPeriodCustomChecklistItem assignee_id on create/change while allowing completion or clearing after deactivation" do
      period = create(:pay_period, :committed, company: company)
      other_company = create(:company)
      outsider = create(:user, organization: other_company.organization, company: other_company, role: :admin)

      expect do
        PayPeriodCustomChecklistItem.create!(company: company, pay_period: period, item_key: "federal_deposit",
          label: "Federal deposit", category: "tax_remittance", assignee: outsider)
      end.to raise_error(ActiveRecord::RecordInvalid, /active staff member/)

      item = PayPeriodCustomChecklistItem.create!(company: company, pay_period: period, item_key: "federal_deposit",
        label: "Federal deposit", category: "tax_remittance", assignee: assignee)

      assignee.update!(active: false)
      expect { item.update!(status: "completed", completed_at: Time.current, completed_by_name: "Admin") }.not_to raise_error
      expect { item.update!(assignee_id: nil) }.not_to raise_error
      expect(item.reload.assignee_id).to be_nil
    end

    it "validates core step defaults and template shape strictly" do
      record = OrganizationFulfillmentStepDefault.new(organization: create(:organization),
        core_step_defaults: { "mail_w2s" => {}, "drop_tax_checks" => { "due_offset_days_from_payday" => 30, "color" => "red" } },
        custom_item_templates: [ template("federal_deposit"), template("federal_deposit", auto_check_signal: "bank_feed", user_id: 1) ])

      expect(record).not_to be_valid
      messages = record.errors.full_messages.join(" | ")
      expect(messages).to include("unknown step \"mail_w2s\"", "whole number from -7 to 14", "unknown setting \"color\"",
        "unknown status hint", "unknown setting \"user_id\"", "repeat item keys federal_deposit")
    end
  end
end
