# frozen_string_literal: true

require "rails_helper"

# Settings → Demo access under enforced RLS as the runtime role: each demo's
# list and switch are visible only inside that demo's own tenant scope, and
# the narrow approval check answers a yes or no from any scope without
# showing rows.
RSpec.describe "Demo access RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization) }
  let!(:live) { create(:company, organization: organization, name: "Live Client") }
  let!(:demo_a) { create_demo_company(organization: organization, name: "Demo A", fixture_key: "demo-access-rls-a") }
  let!(:demo_b) { create_demo_company(organization: organization, name: "Demo B", fixture_key: "demo-access-rls-b") }
  let!(:admin) { create(:user, organization: organization, company: live, role: :admin) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    TenantScope.with_company(demo_a.id) do
      DemoEmailApproval.create!(company: demo_a, email: "tester@example.org", source: "admin_added", created_by: admin)
      DemoAccessSetting.create!(company: demo_a, only_listed_addresses: true, updated_by: admin)
    end
    enforce_as_runtime_role!
  end

  it "registers both tables as direct company-protected tables" do
    %w[demo_email_approvals demo_access_settings].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
      expect(connection.select_value("SELECT relforcerowsecurity FROM pg_class WHERE oid = '#{table}'::regclass")).to be(true)
    end
  end

  it "shows a demo's rows only inside that demo's scope" do
    TenantScope.with_company(demo_a.id) do
      expect(DemoEmailApproval.pluck(:email)).to eq([ "tester@example.org" ])
      expect(DemoAccessSetting.pluck(:only_listed_addresses)).to eq([ true ])
    end
    TenantScope.with_company(demo_b.id) do
      expect(DemoEmailApproval.all).to be_empty
      expect(DemoAccessSetting.all).to be_empty
      expect do
        connection.transaction(requires_new: true) do
          DemoEmailApproval.insert_all!([ { company_id: demo_a.id, email: "sneaky@example.org", source: "admin_added",
            created_at: Time.current, updated_at: Time.current } ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
    expect { DemoEmailApproval.limit(1).load }.to raise_error(TenantScope::MissingContextError, /demo_email_approvals/)
  end

  it "answers only yes or no for the exact demo and address, from any scope" do
    TenantScope.with_company(demo_b.id) do
      expect(DemoEmailApproval.approved?(company_id: demo_a.id, email: " Tester@Example.org ")).to be(true)
      expect(DemoEmailApproval.approved?(company_id: demo_b.id, email: "tester@example.org")).to be(false)
      expect(DemoOutbound.listed?(demo_b, "tester@example.org")).to be(false)
    end
    TenantScope.with_company(live.id) do
      expect(DemoOutbound.listed?(demo_a, "tester@example.org")).to be(true)
      expect(DemoOutbound.listed?(live, "tester@example.org")).to be(false)
    end
  end

  it "never answers about another organization's demo from inside a company scope" do
    other_org_demo = create_demo_company(organization: create(:organization), name: "Elsewhere Demo", fixture_key: "demo-access-rls-x")
    TenantScope.as_system(reason: "Spec fixture") do
      DemoEmailApproval.create!(company: other_org_demo, email: "prospect@example.org", source: "admin_added")
    end
    TenantScope.with_company(demo_a.id) do
      expect(DemoEmailApproval.approved?(company_id: other_org_demo.id, email: "prospect@example.org")).to be(false)
    end
    # Sign-in checks run before any tenant scope.
    expect(DemoEmailApproval.approved?(company_id: other_org_demo.id, email: "prospect@example.org")).to be(true)
  end

  it "treats the switch as on when it is read from another company's scope" do
    TenantScope.with_company(demo_b.id) { expect(DemoAccess.only_listed?(demo_b)).to be(false) }
    # Demo B's switch is off, but demo A's scope can't read it.
    TenantScope.with_company(demo_a.id) { expect(DemoAccess.only_listed?(demo_b)).to be(true) }
  end

  it "enforces org-scoped RLS on demo_organization_email_approvals and scopes its lookup function" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("demo_organization_email_approvals")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).to include("demo_organization_email_approvals")
    expect(connection.select_value("SELECT relforcerowsecurity FROM pg_class WHERE oid = 'demo_organization_email_approvals'::regclass")).to be(true)

    demo_org = create(:organization, demo: true, name: "Isolated Demo Org")
    demo_org_company = create(:company, organization: demo_org, name: "Isolated Demo Primary")
    TenantScope.as_system(reason: "Spec fixture") do
      DemoOrganizationEmailApproval.create!(organization: demo_org, email: "org-admin@example.org", source: "org_admin_invite")
    end

    # Another organization's company scope cannot read rows or probe the lookup function.
    TenantScope.with_company(demo_a.id) do
      expect(DemoOrganizationEmailApproval.all).to be_empty
      expect(DemoOrganizationEmailApproval.approved?(organization_id: demo_org.id, email: "org-admin@example.org")).to be(false)
    end

    # The demo organization's own company scope and unscoped sign-in checks both see the approval.
    TenantScope.with_company(demo_org_company.id) do
      expect(DemoOrganizationEmailApproval.pluck(:email)).to eq([ "org-admin@example.org" ])
      expect(DemoOrganizationEmailApproval.approved?(organization_id: demo_org.id, email: "ORG-ADMIN@example.org")).to be(true)
    end
    # Inside an isolated Tax Practice scope, the lookup answers only for that scope's own organization.
    TenantScope.with_tax_staff(organization.id) do
      expect(DemoOrganizationEmailApproval.approved?(organization_id: demo_org.id, email: "org-admin@example.org")).to be(false)
    end
    TenantScope.with_tax_staff(demo_org.id) do
      expect(DemoOrganizationEmailApproval.approved?(organization_id: demo_org.id, email: "org-admin@example.org")).to be(true)
    end
    expect(DemoOrganizationEmailApproval.approved?(organization_id: demo_org.id, email: "org-admin@example.org")).to be(true)
    expect { DemoOrganizationEmailApproval.limit(1).load }.to raise_error(TenantScope::MissingContextError, /demo_organization_email_approvals/)
  end
end
