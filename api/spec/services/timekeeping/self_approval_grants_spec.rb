# frozen_string_literal: true

require "rails_helper"

# Finding 3: who may change "Approvers can approve their own time" follows
# time-lock administration's staff checks, plus Client management.
RSpec.describe Timekeeping::SelfApprovalGrants do
  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:company) { create_live_demo_company(organization: organization, fixture_key: "self-appr-grants") }
  let(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:assigned_manager) do
    create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: true).tap do |user|
      CompanyAssignment.create!(user: user, company: company, granted_by: org_admin)
    end
  end
  let(:unassigned_manager) { create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: true) }
  let(:no_client_management) do
    create(:user, role: :accountant, organization: organization, company: company, explicit_company_assignments: true).tap do |user|
      CompanyAssignment.create!(user: user, company: company, granted_by: org_admin, client_management: false)
    end
  end
  let(:other_company) { create_live_demo_company(organization: other_organization, name: "Other Live Demo", fixture_key: "self-appr-other") }
  let(:other_org_admin) { create(:user, role: :org_admin, organization: other_organization, company: other_company) }

  def allowed?(user, target = company) = described_class.can_administer?(user: user, company: target)

  it "allows organization admins and assigned staff with Client management" do
    expect(allowed?(org_admin)).to be(true)
    expect(allowed?(assigned_manager)).to be(true)
  end

  it "refuses staff without an active assignment, without Client management, or from another organization" do
    expect(allowed?(unassigned_manager)).to be(false)
    expect(allowed?(no_client_management)).to be(false)
    expect(allowed?(other_org_admin)).to be(false)
  end

  it "refuses an inactive login, a practice copy, and a company or organization that isn't active" do
    assigned_manager.update_columns(active: false)
    expect(allowed?(assigned_manager.reload)).to be(false)

    allow(company).to receive(:practice_copy?).and_return(true)
    expect(allowed?(org_admin, company)).to be(false)

    fresh = Company.find(company.id)
    allow(fresh).to receive(:active?).and_return(false)
    expect(allowed?(org_admin, fresh)).to be(false)

    inactive_org = Company.find(company.id)
    allow(inactive_org.organization).to receive(:active?).and_return(false)
    expect(allowed?(org_admin, inactive_org)).to be(false)
  end

  it "rechecks under the organization and company locks before writing" do
    service = described_class.new(company: company, actor: org_admin)
    expect(OrganizationLock).to receive(:acquire!).with(organization.id, mode: "FOR SHARE").and_call_original
    TenantScope.with_company(company.id) do
      expect { service.revoke!(grant_id: 999_999, reason: "Not there") }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("self_approval_grant_not_found") }
    end

    allow(OrganizationLock).to receive(:acquire!).and_return(other_organization)
    TenantScope.with_company(company.id) do
      expect { service.revoke!(grant_id: 1, reason: "x") }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("self_approval_grants_forbidden") }
    end
  end
end
