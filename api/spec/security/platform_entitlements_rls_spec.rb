# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Platform entitlements RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:company_a2) { create(:company, organization: org_a) }
  let!(:company_b) { create(:company, organization: org_b) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
  end

  def organization_row(organization)
    OrganizationEntitlement.create!(organization: organization, effective_on: Date.new(2026, 12, 6), version: 1,
      enforcement_mode: "advisory", reason: "RLS fixture")
  end

  def company_row(company)
    CompanyEntitlement.create!(company: company, organization: company.organization, effective_on: Date.new(2026, 12, 6),
      version: 1, plan_key: "base", enforcement_mode: "advisory", reason: "RLS fixture")
  end

  it "registers organization_entitlements as org-protected and company_entitlements as company-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("organization_entitlements", "company_entitlements")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).to include("organization_entitlements")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).not_to include("company_entitlements")

    TenantScope.as_system(reason: "Verify platform entitlement RLS policies") do
      RlsDatabase.install!(connection)
      expect(RlsDatabase.policy_mismatches(connection, %w[organization_entitlements company_entitlements])).to be_empty
    end

    org_policy = RlsDatabase.policy_definitions(connection, "public.organization_entitlements").map { |row| row["qual"].to_s }.join(" ")
    company_policy = RlsDatabase.policy_definitions(connection, "public.company_entitlements").map { |row| row["qual"].to_s }.join(" ")
    expect(org_policy).to include("organization_id")
    expect(company_policy).to include("company_id")
  end

  it "isolates both tables across tenants under payroll_app NOBYPASSRLS" do
    enforce_as_runtime_role!

    org_a_row = TenantScope.with_company(company_a.id) { organization_row(org_a) }
    org_b_row = TenantScope.with_company(company_b.id) { organization_row(org_b) }
    company_a_row = TenantScope.with_company(company_a.id) { company_row(company_a) }
    company_a2_row = TenantScope.with_company(company_a2.id) { company_row(company_a2) }
    company_b_row = TenantScope.with_company(company_b.id) { company_row(company_b) }

    TenantScope.with_company(company_a.id) do
      expect(OrganizationEntitlement.where(id: org_a_row.id).count).to eq(1)
      expect(OrganizationEntitlement.where(id: org_b_row.id).count).to eq(0)
      expect(CompanyEntitlement.where(id: company_a_row.id).count).to eq(1)
      expect(CompanyEntitlement.where(id: [ company_a2_row.id, company_b_row.id ]).count).to eq(0)
      expect(OrganizationEntitlement.where(id: org_b_row.id).update_all(enforcement_mode: "enforced")).to eq(0)
      expect(CompanyEntitlement.where(id: company_b_row.id).update_all(enforcement_mode: "enforced")).to eq(0)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) { organization_row(org_b) }
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { company_row(company_b) }
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)

      expect(PlatformEntitlements.for_organization(org_a).record).to eq(org_a_row)
    end

    TenantScope.with_company(company_b.id) do
      expect(OrganizationEntitlement.find(org_b_row.id).enforcement_mode).to eq("advisory")
      expect(CompanyEntitlement.find(company_b_row.id).enforcement_mode).to eq("advisory")
    end

    expect { OrganizationEntitlement.limit(1).load }.to raise_error(TenantScope::MissingContextError, /organization_entitlements/)
    expect { CompanyEntitlement.limit(1).load }.to raise_error(TenantScope::MissingContextError, /company_entitlements/)

    TenantScope.as_system(reason: "Verify entitlements across tenants") do
      expect(OrganizationEntitlement.where(id: [ org_a_row.id, org_b_row.id ]).count).to eq(2)
      expect(CompanyEntitlement.where(id: [ company_a_row.id, company_a2_row.id, company_b_row.id ]).count).to eq(3)
    end
  end

  it "writes organization and company entitlements via Updater under payroll_app NOBYPASSRLS without 42501 errors" do
    super_admin = create(:user, company: company_a, role: :super_admin)
    updater = PlatformEntitlements::Updater.new(
      actor: super_admin,
      session_claims: { "two_factor_enabled" => true, "fva" => [ 0, 0 ], "iat" => Time.current.to_i }
    )

    enforce_as_runtime_role!

    org_result = updater.update_organization!(
      organization: org_a,
      params: {
        enforcement_mode: "advisory",
        enabled_module_keys: %w[org.firm_ops],
        limits: { client_limit: 10 },
        reason: "RLS runtime role org write"
      }
    )
    expect(org_result.record).to be_persisted
    expect(org_result.record.version).to eq(1)
    expect(org_a.reload.client_limit).to eq(10)

    company_result = updater.update_company!(
      company: company_a,
      params: {
        plan_key: "portals_hr",
        enforcement_mode: "advisory",
        reason: "RLS runtime role company write"
      }
    )
    expect(company_result.record).to be_persisted
    expect(company_result.record.version).to eq(1)
    expect(company_result.record.plan_key).to eq("portals_hr")
  end
end
