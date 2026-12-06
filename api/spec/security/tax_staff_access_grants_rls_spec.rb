# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tax staff access grants RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization, status: "active") }
  let!(:org_b) { create(:organization, status: "active") }
  let!(:company_a) { create(:company, organization: org_a, name: "Tax RLS Co A") }
  let!(:company_b) { create(:company, organization: org_b, name: "Tax RLS Co B") }
  let!(:user_a) { create(:user, organization: org_a, company: company_a, role: :tax_only) }
  let!(:user_b) { create(:user, organization: org_b, company: company_b, role: :tax_only) }
  let!(:admin_a) { create(:user, organization: org_a, company: company_a, role: :org_admin) }
  let!(:admin_b) { create(:user, organization: org_b, company: company_b, role: :org_admin) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
  end

  it "registers tax_staff_access_grants as org-protected in RlsTables and installs an organization_id policy matching RlsDatabase" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("tax_staff_access_grants")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).to include("tax_staff_access_grants")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("tax_staff_access_grants")

    TenantScope.as_system(reason: "Verify Tax staff grants RLS policy before switching to runtime role") do
      RlsDatabase.install!(connection)
      expect(RlsDatabase.policy_mismatches(connection, [ "tax_staff_access_grants" ])).to be_empty
    end

    definitions = RlsDatabase.policy_definitions(connection, "public.tax_staff_access_grants")
    expect(definitions).not_to be_empty
    expect(definitions.map { |row| row["qual"].to_s }.join(" ")).to include("organization_id")
    expect(definitions.map { |row| row["with_check"].to_s }.join(" ")).to include("organization_id")
  end

  it "isolates tax_staff_access_grants across organizations under payroll_app NOBYPASSRLS" do
    enforce_as_runtime_role!

    grant_a = TenantScope.with_company(company_a.id) do
      TaxStaffAccessGrant.create!(
        organization: org_a,
        user: user_a,
        tax_role: "admin",
        status: "active",
        granted_by: admin_a,
        granted_at: Time.current
      )
    end

    grant_b = TenantScope.with_company(company_b.id) do
      TaxStaffAccessGrant.create!(
        organization: org_b,
        user: user_b,
        tax_role: "employee",
        status: "active",
        granted_by: admin_b,
        granted_at: Time.current
      )
    end

    # Org A context sees only org A grants and cannot insert, read, update, or delete org B grants.
    TenantScope.with_company(company_a.id) do
      expect(TaxStaffAccessGrant.where(id: grant_a.id).count).to eq(1)
      expect(TaxStaffAccessGrant.where(id: grant_b.id).count).to eq(0)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO tax_staff_access_grants
                (organization_id, user_id, tax_role, status, granted_at, metadata, created_at, updated_at)
              VALUES (?, ?, 'employee', 'active', NOW(), '{}'::jsonb, NOW(), NOW())
            SQL
            org_b.id, user_b.id
          ]))
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)

      updated_rows = TaxStaffAccessGrant.where(id: grant_b.id).update_all(tax_role: "admin")
      expect(updated_rows).to eq(0)

      deleted_rows = TaxStaffAccessGrant.where(id: grant_b.id).delete_all
      expect(deleted_rows).to eq(0)
    end

    # Org B context sees only org B grants and confirms grant_b was untouched.
    TenantScope.with_company(company_b.id) do
      expect(TaxStaffAccessGrant.where(id: grant_b.id).count).to eq(1)
      expect(TaxStaffAccessGrant.find(grant_b.id).tax_role).to eq("employee")
      expect(TaxStaffAccessGrant.where(id: grant_a.id).count).to eq(0)
    end

    # Missing tenant context is refused.
    expect { TaxStaffAccessGrant.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /tax_staff_access_grants/)

    # System scope can verify across organizations.
    TenantScope.as_system(reason: "Verify Tax grants across organizations") do
      expect(TaxStaffAccessGrant.where(id: [ grant_a.id, grant_b.id ]).count).to eq(2)
    end
  end
end
