# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207010000_create_organization_module_switches")

RSpec.describe "Organization module switches RLS isolation and migration backfill", :rls, type: :model do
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

  def create_switch(organization, key: OrganizationModuleSwitch::FIRM_OPS_KEY)
    OrganizationModuleSwitch.create!(
      organization: organization,
      key: key,
      turned_on_at: Time.current,
      checks: { "organization_active" => { "status" => "passed" } }
    )
  end

  it "dual-registers organization_module_switches in RLS_PROTECTED_TABLES and RLS_ORG_PROTECTED_TABLES with a matching org-scoped policy" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("organization_module_switches")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).to include("organization_module_switches")

    TenantScope.as_system(reason: "Verify organization_module_switches RLS policy") do
      RlsDatabase.install!(connection)
      expect(RlsDatabase.policy_mismatches(connection, %w[organization_module_switches])).to be_empty
    end

    policy = RlsDatabase.policy_definitions(connection, "public.organization_module_switches")
      .map { |row| row["qual"].to_s }
      .join(" ")
    expect(policy).to include("organization_id")
  end

  it "isolates organization_module_switches across organizations under payroll_app NOBYPASSRLS" do
    enforce_as_runtime_role!

    org_a_switch = TenantScope.with_company(company_a.id) { create_switch(org_a) }
    org_b_switch = TenantScope.with_company(company_b.id) { create_switch(org_b) }

    # Any company in org_a can see org_a's switch, but cannot read, update, or insert org_b's switches.
    [ company_a, company_a2 ].each do |company|
      TenantScope.with_company(company.id) do
        expect(OrganizationModuleSwitch.where(id: org_a_switch.id).count).to eq(1)
        expect(OrganizationModuleSwitch.where(id: org_b_switch.id).count).to eq(0)
        expect(OrganizationModuleSwitch.where(id: org_b_switch.id).update_all(off_reason: "Cross-tenant tamper")).to eq(0)

        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            create_switch(org_b, key: OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)
      end
    end

    TenantScope.with_company(company_b.id) do
      expect(OrganizationModuleSwitch.find(org_b_switch.id).off_reason).to be_nil
    end

    # Missing tenant context is refused before querying Postgres.
    expect { OrganizationModuleSwitch.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /organization_module_switches/)

    # System scope sees across organizations.
    TenantScope.as_system(reason: "Verify organization module switches across tenants") do
      expect(OrganizationModuleSwitch.where(id: [ org_a_switch.id, org_b_switch.id ]).count).to eq(2)
    end
  end

  it "idempotently backfills open org.tax_staff_shared_login switches for organizations with tax_staff_shared_login_enabled = true" do
    org_enabled = create(:organization, tax_staff_shared_login_enabled: true)
    org_disabled = create(:organization, tax_staff_shared_login_enabled: false)
    org_already_open = create(:organization, tax_staff_shared_login_enabled: true)

    existing_switch = TenantScope.as_system(reason: "Seed pre-existing open switch") do
      OrganizationModuleSwitch.create!(
        organization: org_already_open,
        key: OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
        turned_on_at: 1.day.ago,
        checks: { "preexisting" => true }
      )
    end

    migration = CreateOrganizationModuleSwitches.new
    migration.send(:backfill_tax_staff_shared_login_switches)
    # Re-running the backfill is strictly idempotent and creates no duplicates.
    migration.send(:backfill_tax_staff_shared_login_switches)

    TenantScope.as_system(reason: "Verify backfilled switches") do
      backfilled = OrganizationModuleSwitch.for_organization(org_enabled)
        .for_key(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY).open.to_a
      expect(backfilled.size).to eq(1)
      expect(backfilled.first.checks).to eq("backfilled" => true)
      expect(backfilled.first.turned_on_by_id).to be_nil

      expect(OrganizationModuleSwitch.for_organization(org_disabled)
        .for_key(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY)).to be_empty

      already = OrganizationModuleSwitch.for_organization(org_already_open)
        .for_key(OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY).open.to_a
      expect(already.map(&:id)).to eq([ existing_switch.id ])
      expect(already.first.checks).to eq("preexisting" => true)
    end
  end
end
