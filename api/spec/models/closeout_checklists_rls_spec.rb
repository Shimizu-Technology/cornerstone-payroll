# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Close-out checklist tables RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:company_a2) { create(:company, organization: org_a) }
  let!(:company_b) { create(:company, organization: org_b) }
  let!(:period_a) { TenantScope.with_company(company_a.id) { create(:pay_period, :committed, company: company_a) } }
  let!(:period_b) { TenantScope.with_company(company_b.id) { create(:pay_period, :committed, company: company_b) } }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
  end

  def org_defaults(organization)
    OrganizationFulfillmentStepDefault.create!(organization: organization, core_step_defaults: { "drop_tax_checks" => { "enabled" => false } })
  end

  def company_override(company, key)
    CompanyChecklistItemOverride.create!(company: company, organization: company.organization, item_key: key,
      source: "company_custom", label: "Child support", category: "garnishment_remittance")
  end

  def run_item(period, key)
    PayPeriodCustomChecklistItem.create!(company: period.company, pay_period: period, item_key: key, label: "Federal deposit",
      category: "tax_remittance")
  end

  it "registers the org defaults table in both RLS lists and the company tables as company-scoped, with matching policies" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(
      "organization_fulfillment_step_defaults", "company_checklist_item_overrides", "pay_period_custom_checklist_items"
    )
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).to include("organization_fulfillment_step_defaults")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).not_to include("company_checklist_item_overrides", "pay_period_custom_checklist_items")

    tables = %w[organization_fulfillment_step_defaults company_checklist_item_overrides pay_period_custom_checklist_items]
    TenantScope.as_system(reason: "Verify close-out checklist RLS policies") do
      RlsDatabase.install!(connection)
      expect(RlsDatabase.policy_mismatches(connection, tables)).to be_empty
    end

    org_policy = RlsDatabase.policy_definitions(connection, "public.organization_fulfillment_step_defaults").map { |row| row["qual"].to_s }.join(" ")
    expect(org_policy).to include("organization_id")
    company_policy = RlsDatabase.policy_definitions(connection, "public.pay_period_custom_checklist_items").map { |row| row["qual"].to_s }.join(" ")
    expect(company_policy).to include("company_id = app_current_company_id()")
  end

  it "isolates every checklist table across tenants under payroll_app NOBYPASSRLS" do
    enforce_as_runtime_role!

    defaults_a = TenantScope.with_company(company_a.id) { org_defaults(org_a) }
    defaults_b = TenantScope.with_company(company_b.id) { org_defaults(org_b) }
    override_a = TenantScope.with_company(company_a.id) { company_override(company_a, "company_child_support") }
    override_b = TenantScope.with_company(company_b.id) { company_override(company_b, "company_child_support") }
    item_a = TenantScope.with_company(company_a.id) { run_item(period_a, "federal_deposit") }
    item_b = TenantScope.with_company(company_b.id) { run_item(period_b, "federal_deposit") }

    # Organization defaults are visible to every company in the organization, never another organization.
    [ company_a, company_a2 ].each do |company|
      TenantScope.with_company(company.id) do
        expect(OrganizationFulfillmentStepDefault.where(id: defaults_a.id).count).to eq(1)
        expect(OrganizationFulfillmentStepDefault.where(id: defaults_b.id).count).to eq(0)
        expect(OrganizationFulfillmentStepDefault.where(id: defaults_b.id).update_all(custom_item_templates: [])).to eq(0)
      end
    end

    TenantScope.with_company(company_a.id) do
      expect(CompanyChecklistItemOverride.where(id: [ override_a.id, override_b.id ]).pluck(:id)).to eq([ override_a.id ])
      expect(PayPeriodCustomChecklistItem.where(id: [ item_a.id, item_b.id ]).pluck(:id)).to eq([ item_a.id ])
      expect(PayPeriodCustomChecklistItem.where(id: item_b.id).update_all(status: "cancelled")).to eq(0)
      expect(CompanyChecklistItemOverride.where(id: override_b.id).delete_all).to eq(0)

      expect { ActiveRecord::Base.transaction(requires_new: true) { org_defaults(org_b) } }
        .to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)
      expect { ActiveRecord::Base.transaction(requires_new: true) { company_override(company_b, "company_other") } }
        .to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)
      expect { ActiveRecord::Base.transaction(requires_new: true) { run_item(period_b, "drt_deposit") } }
        .to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)
    end

    # A sibling company in the same organization sees neither company A's overrides nor its run items.
    TenantScope.with_company(company_a2.id) do
      expect(CompanyChecklistItemOverride.where(id: override_a.id).count).to eq(0)
      expect(PayPeriodCustomChecklistItem.where(id: item_a.id).count).to eq(0)
    end

    TenantScope.with_company(company_b.id) do
      expect(PayPeriodCustomChecklistItem.find(item_b.id).status).to eq("pending")
      expect(CompanyChecklistItemOverride.find(override_b.id)).to be_present
    end

    expect { PayPeriodCustomChecklistItem.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /pay_period_custom_checklist_items/)
    expect { OrganizationFulfillmentStepDefault.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /organization_fulfillment_step_defaults/)

    TenantScope.as_system(reason: "Verify checklist rows across tenants") do
      expect(OrganizationFulfillmentStepDefault.where(id: [ defaults_a.id, defaults_b.id ]).count).to eq(2)
      expect(PayPeriodCustomChecklistItem.where(id: [ item_a.id, item_b.id ]).count).to eq(2)
    end
  end

  it "enforces run item status and completion invariants in the database" do
    item = TenantScope.with_company(company_a.id) { run_item(period_a, "federal_deposit") }
    TenantScope.with_company(company_a.id) do
      expect { ActiveRecord::Base.transaction(requires_new: true) { item.update_columns(status: "skipped") } }
        .to raise_error(ActiveRecord::StatementInvalid, /status_check/)
      expect { ActiveRecord::Base.transaction(requires_new: true) { item.update_columns(status: "completed") } }
        .to raise_error(ActiveRecord::StatementInvalid, /completed_fields_check/)
      expect { ActiveRecord::Base.transaction(requires_new: true) { item.update_columns(completed_by_name: "Someone") } }
        .to raise_error(ActiveRecord::StatementInvalid, /completion_check/)
      expect { ActiveRecord::Base.transaction(requires_new: true) { run_item(period_a, "federal_deposit") } }
        .to raise_error(ActiveRecord::RecordNotUnique)
    end
  end
end
