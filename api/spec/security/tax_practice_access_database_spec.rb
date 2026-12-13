# frozen_string_literal: true

require "rails_helper"

# p2.03 (#970): the database half of demo organizations, counsel clearance,
# standalone tax_only logins and the Tax staff grant lookup, proven under the
# real non-owner payroll_app role where privileges matter.
RSpec.describe "Tax Practice access database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:company_b) { create(:company, organization: org_b) }
  let!(:admin_a) { create(:user, organization: org_a, company: company_a, role: :org_admin) }
  let!(:staff_a) { create(:user, organization: org_a, company: company_a, role: :accountant) }
  let!(:staff_b) { create(:user, organization: org_b, company: company_b, role: :accountant) }
  let(:signature) { TaxPracticeAccessGuards::GRANT_LOOKUP_SIGNATURE }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def lookup(user, organization)
    TaxStaffAccessGrant.lookup_active(user_id: user.id, organization_id: organization.id)
  end

  def seed_grants!
    TenantScope.as_system(reason: "Seed spec grants") do
      @grant_a = TaxStaffAccessGrant.create!(organization: org_a, user: staff_a, tax_role: "admin", status: "active", granted_at: Time.current)
      TaxStaffAccessGrant.create!(organization: org_b, user: staff_b, tax_role: "employee", status: "active", granted_at: Time.current)
      OrganizationComplianceClearance.create!(organization: org_a, kind: "tax_practice_counsel", granted_by: admin_a,
        granted_at: Time.current, reason: "Counsel memo")
    end
  end

  it "classifies organization_compliance_clearances as a Payroll organization table and registers the lookup" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("organization_compliance_clearances")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).to include("organization_compliance_clearances")
    expect(RlsTables::ISOLATED_PROTECTED_TABLES).not_to include("organization_compliance_clearances")
    expect(RlsDatabase.table_status(connection).pluck("table")).to include("organization_compliance_clearances")
    expect(TenantScope.as_system(reason: "Compare policies") { RlsDatabase.policy_mismatches(connection, [ "organization_compliance_clearances" ]) })
      .to eq([])
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS).to include(signature => "s")
    expect(RlsDatabase.isolated_function_status(connection).fetch(signature)).to include(
      "installed" => true, "security_definer" => true, "volatility" => "s", "search_path_pinned" => true,
      "row_security_off" => true, "public_can_execute" => false, "grant_option_granted" => false
    )
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "refuses a non-tax_only/non-tax_client login without a company and allows standalone tax_only and tax_client logins" do
    tax_only = create(:user, organization: org_a, company: nil, role: :tax_only)
    expect(tax_only.reload.company_id).to be_nil
    tax_client = create(:user, organization: org_a, company: nil, role: :tax_client)
    expect(tax_client.reload.company_id).to be_nil

    manager = build(:user, organization: org_a, company: nil, role: :manager)
    expect(manager).not_to be_valid
    expect(manager.errors[:company]).to include("must exist")
    expect {
      connection.transaction(requires_new: true) { User.where(id: staff_a.id).update_all(company_id: nil) }
    }.to raise_error(ActiveRecord::StatementInvalid, /users_company_required_unless_tax_only/)
    expect {
      connection.transaction(requires_new: true) { User.where(id: tax_only.id).update_all(role: User.roles.fetch("manager")) }
    }.to raise_error(ActiveRecord::StatementInvalid, /users_company_required_unless_tax_only/)
  end

  it "keeps at most one active clearance per organization and kind" do
    seed_grants!
    expect {
      TenantScope.as_system(reason: "Duplicate clearance") do
        OrganizationComplianceClearance.insert_all!([ { organization_id: org_a.id, kind: "tax_practice_counsel",
          granted_by_id: admin_a.id, granted_at: Time.current, reason: "Again", created_at: Time.current, updated_at: Time.current } ])
      end
    }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  context "as the payroll_app runtime role" do
    before do
      seed_grants!
      enforce_as_runtime_role!
    end

    it "passes the isolated and Payroll runtime verifiers" do
      expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
      expect(RlsDatabase.verify_runtime!(connection)).to be(true)
      expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)
      expect(RlsDatabase.enforcement_summary(connection)).to include("phase" => "enforced")
    end

    it "reads one active grant before any scope, never another organization's, and nothing once revoked" do
      found = lookup(staff_a, org_a)
      expect(found).to have_attributes(id: @grant_a.id, organization_id: org_a.id, user_id: staff_a.id, tax_role: "admin", status: "active")
      expect(lookup(staff_a, org_b)).to be_nil
      expect(lookup(staff_b, org_a)).to be_nil

      # Direct reads of the Payroll organization table stay closed before any scope.
      expect { TaxStaffAccessGrant.where(user_id: staff_a.id).to_a }.to raise_error(TenantScope::MissingContextError)

      TenantScope.as_system(reason: "Revoke spec grant") do
        @grant_a.update!(status: "revoked", revoked_at: Time.current, revoked_by: admin_a)
      end
      expect(lookup(staff_a, org_a)).to be_nil
    end

    it "never answers for an employee, client, employee-app, time supervisor or tax_client identity, even with a grant row" do
      expect(TaxPracticeAccessGuards::INELIGIBLE_ROLE_VALUES)
        .to eq(User.roles.values_at("employee", "client", "portal_employee", "time_supervisor", "tax_client"))
      %w[employee client portal_employee time_supervisor tax_client].each do |role|
        TenantScope.as_system(reason: "Change spec role") { staff_a.update_column(:role, User.roles.fetch(role)) }
        expect(lookup(staff_a, org_a)).to be_nil, "expected no grant for #{role}"
      end
      TenantScope.as_system(reason: "Restore spec role") { staff_a.update_column(:role, User.roles.fetch("accountant")) }
      expect(lookup(staff_a, org_a)).to be_present
    end

    it "answers only for the active scope's own organization" do
      expect(TenantScope.with_tax_staff(org_a.id) { lookup(staff_a, org_a) }).to be_present
      expect(TenantScope.with_tax_staff(org_b.id) { lookup(staff_a, org_a) }).to be_nil
      expect(TenantScope.with_company(company_b.id) { lookup(staff_a, org_a) }).to be_nil
      expect(TenantScope.with_company(company_a.id) { lookup(staff_a, org_a) }).to be_present
    end

    it "reads counsel clearance under Payroll as_system and only the owning organization's company scope" do
      expect(TenantScope.as_system(reason: "Readiness") { OrganizationComplianceClearance.active_for?(org_a, "tax_practice_counsel") })
        .to be(true)
      expect(TenantScope.with_company(company_a.id) { OrganizationComplianceClearance.count }).to eq(1)
      expect(TenantScope.with_company(company_b.id) { OrganizationComplianceClearance.count }).to eq(0)
      expect(TenantScope.with_tax_staff(org_a.id) { connection.select_value("SELECT count(*) FROM tax_staff_grant_lookup(#{staff_a.id}, #{org_a.id})") })
        .to eq(1)
    end

    it "refuses flipping organizations.demo even for the runtime role" do
      expect {
        connection.transaction(requires_new: true) do
          TenantScope.as_system(reason: "Flip demo") { Organization.where(id: org_a.id).update_all(demo: true) }
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /organizations.demo is set at creation/)
    end
  end
end
