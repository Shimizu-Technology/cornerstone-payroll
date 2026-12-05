# frozen_string_literal: true

require "rails_helper"

RSpec.describe CompanyStaffAccess do
  let(:organization) { create(:organization, status: "active") }
  let(:other_organization) { create(:organization, status: "active") }
  let(:company) { create(:company, organization: organization) }
  let(:other_company) { create(:company, organization: organization) }
  let(:foreign_company) { create(:company, organization: other_organization) }

  describe ".active_staff_for_company? and .active_staff_user" do
    %w[org_admin admin super_admin].each do |role|
      it "allows an active #{role} in the same organization" do
        staff = create(:user, company: other_company, organization: organization, role: role, active: true)

        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(true)
        expect(described_class.active_staff_user(user_id: staff.id, company: company)).to eq(staff)
      end
    end

    %w[accountant manager].each do |role|
      it "allows an active #{role} with an active explicit CompanyAssignment" do
        staff = create(:user, company: other_company, organization: organization, role: role, active: true)
        create(:company_assignment, user: staff, company: company, expires_at: 1.day.from_now)

        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(true)
        expect(described_class.active_staff_user(user_id: staff.id, company: company)).to eq(staff)
      end

      it "allows an active #{role} with zero explicit assignments only for their home company" do
        staff = create(:user, company: company, organization: organization, role: role, active: true)

        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(true)
        expect(described_class.active_staff_for_company?(user_id: staff.id, company: other_company)).to be(false)
      end

      it "refuses a #{role} whose last explicit CompanyAssignment expired even when user.company_id == company.id" do
        staff = create(:user, company: company, organization: organization, role: role, active: true)
        assignment = create(:company_assignment, user: staff, company: company, expires_at: 1.hour.from_now)

        # Warm memoized accessible_company_ids on the in-memory User instance before revoking.
        expect(staff.accessible_company_ids).to include(company.id)
        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(true)

        assignment.update!(expires_at: 1.minute.ago)

        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(false)
        expect(described_class.active_staff_user(user_id: staff.id, company: company)).to be_nil
      end

      it "refuses a #{role} after their last explicit CompanyAssignment is physically deleted even when user.company_id == company.id" do
        staff = create(:user, company: company, organization: organization, role: role, active: true)
        assignment = create(:company_assignment, user: staff, company: company)

        expect(staff.reload.explicit_company_assignments?).to be(true)
        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(true)

        assignment.destroy!

        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(false)
        expect(described_class.active_staff_user(user_id: staff.id, company: company)).to be_nil
      end

      it "preserves legacy home-company access for a #{role} after deleting a temporary practice-copy grant" do
        sandbox = create(
          :company,
          organization: organization,
          payroll_environment: "migration_rehearsal",
          migration_source_company: company,
          migration_rehearsal_status: "ready",
          test_workspace_purpose: "sandbox",
          test_workspace_expires_at: 1.day.from_now
        )
        staff = create(:user, company: company, organization: organization, role: role, active: true)
        grant = create(:company_assignment, user: staff, company: sandbox, workspace_access_level: "operator", expires_at: 1.hour.from_now)

        expect(staff.reload.explicit_company_assignments?).to be(false)
        expect(described_class.active_staff_for_company?(user_id: staff.id, company: sandbox)).to be(true)

        grant.destroy!

        expect(staff.reload.explicit_company_assignments?).to be(false)
        expect(described_class.active_staff_for_company?(user_id: staff.id, company: sandbox)).to be(false)
        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(true)
      end
    end

    it "refuses a deactivated staff user and bypasses ActiveRecord query cache" do
      staff = create(:user, company: company, organization: organization, role: "org_admin", active: true)

      User.cache do
        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(true)
        User.where(id: staff.id).update_all(active: false)
        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(false)
        expect(described_class.active_staff_user(user_id: staff.id, company: company)).to be_nil
      end
    end

    it "refuses staff users from another organization (including org_admin and super_admin)" do
      %w[org_admin super_admin accountant].each do |role|
        foreign_staff = create(:user, company: foreign_company, organization: other_organization, role: role, active: true)

        expect(described_class.active_staff_for_company?(user_id: foreign_staff.id, company: company)).to be(false)
        expect(described_class.active_staff_user(user_id: foreign_staff.id, company: company)).to be_nil
      end
    end

    it "refuses client and employee roles even when assigned to the company" do
      client_user = create(:user, :with_client_assignment, company: company, organization: organization, role: "client", active: true)
      employee_user = create(:user, company: company, organization: organization, role: "employee", active: true)
      portal_employee = create(:user, company: company, organization: organization, role: "portal_employee", active: true)

      [ client_user, employee_user, portal_employee ].each do |non_staff|
        expect(described_class.active_staff_for_company?(user_id: non_staff.id, company: company)).to be(false)
        expect(described_class.active_staff_user(user_id: non_staff.id, company: company)).to be_nil
      end
    end

    it "enforces the requested StaffRolePolicy capability including delegated client_management" do
      org_admin = create(:user, company: company, organization: organization, role: "org_admin", active: true)
      accountant = create(:user, company: other_company, organization: organization, role: "accountant", active: true)
      assignment = create(:company_assignment, user: accountant, company: company)

      expect(described_class.active_staff_for_company?(user_id: accountant.id, company: company, capability: :payroll_operations)).to be(true)
      expect(described_class.active_staff_for_company?(user_id: accountant.id, company: company, capability: :manage_organization)).to be(false)
      expect(described_class.active_staff_for_company?(user_id: accountant.id, company: company, capability: :manage_client_configuration)).to be(false)

      assignment.update!(client_management: true, granted_by: org_admin)

      expect(described_class.active_staff_for_company?(user_id: accountant.id, company: company, capability: :manage_client_configuration)).to be(true)
    end

    it "refuses staff (including same-org super_admin) when their organization is inactive" do
      %w[org_admin super_admin accountant].each do |role|
        staff = create(:user, company: company, organization: organization, role: role, active: true)
        organization.update!(status: "inactive")

        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(false)
        expect(described_class.active_staff_user(user_id: staff.id, company: company)).to be_nil

        organization.update!(status: "active")
      end
    end

    it "refuses staff (including org_admin and super_admin) when the target company is inactive" do
      %w[org_admin super_admin accountant manager].each do |role|
        staff = create(:user, company: company, organization: organization, role: role, active: true)
        company.update!(active: false)

        expect(described_class.active_staff_for_company?(user_id: staff.id, company: company)).to be(false)
        expect(described_class.active_staff_user(user_id: staff.id, company: company)).to be_nil

        company.update!(active: true)
      end
    end

    it "returns false/nil for blank user_id or nil company" do
      staff = create(:user, company: company, organization: organization, role: "org_admin", active: true)

      expect(described_class.active_staff_for_company?(user_id: nil, company: company)).to be(false)
      expect(described_class.active_staff_for_company?(user_id: staff.id, company: nil)).to be(false)
      expect(described_class.active_staff_user(user_id: -1, company: company)).to be_nil
    end
  end
end
