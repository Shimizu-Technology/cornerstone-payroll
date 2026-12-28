require "rails_helper"

RSpec.describe User, type: :model do
  describe "invitation_status defaults" do
    it "uses the schema default for new records" do
      company = create(:company)

      user = User.new(
        company: company,
        email: "default-status@example.com",
        name: "Default Status",
        role: "admin",
        active: true
      )

      expect(user).to be_valid
      expect(user.invitation_status).to eq("accepted")
    end
  end

  describe "#accessible_company_ids" do
    it "scopes legacy admins to companies in their organization" do
      organization = create(:organization)
      company = create(:company, organization: organization)
      sibling_company = create(:company, organization: organization)
      foreign_company = create(:company)
      user = User.create!(
        company: company,
        organization: organization,
        email: "admin-access@example.com",
        name: "Admin",
        role: "admin",
        active: true
      )

      expect(user.accessible_company_ids).to match_array([ company.id, sibling_company.id ])
      expect(user.accessible_company_ids).not_to include(foreign_company.id)
    end

    it "allows super admins to access all companies" do
      company = create(:company)
      foreign_company = create(:company)
      user = User.create!(
        company: company,
        organization: company.organization,
        email: "super-admin-access@example.com",
        name: "Super Admin",
        role: "super_admin",
        active: true
      )

      expect(user.accessible_company_ids).to match_array([ company.id, foreign_company.id ])
    end

    it "ignores stale assignments to companies outside the user's organization" do
      organization = create(:organization)
      company = create(:company, organization: organization)
      assigned_company = create(:company, organization: organization)
      foreign_company = create(:company)
      user = create(:user, company: company, organization: organization, role: "accountant")
      CompanyAssignment.create!(user: user, company: assigned_company)
      stale_assignment = CompanyAssignment.new(user: user, company: foreign_company)
      stale_assignment.save!(validate: false)

      expect(user.accessible_company_ids).to eq([ assigned_company.id ])
    end

    it "filters archived workspaces when assignments are loaded without their companies" do
      organization = create(:organization)
      home_company = create(:company, organization: organization)
      assigned_company = create(:company, organization: organization)
      archived_workspace = create(
        :company,
        organization: organization,
        active: false,
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox",
        migration_source_company: home_company,
        migration_rehearsal_status: "ready",
        test_workspace_archived_at: Time.current
      )
      user = create(:user, company: home_company, organization: organization, role: "accountant")
      CompanyAssignment.create!(user: user, company: assigned_company)
      CompanyAssignment.create!(user: user, company: archived_workspace, workspace_access_level: "operator")
      user.reload.company_assignments.load

      expect(user.company_assignments).to all(satisfy { |assignment| !assignment.association(:company).loaded? })
      expect(user.accessible_company_ids).to eq([ assigned_company.id ])
    end

    it "never falls back to home company after a staff user's explicit assignments are revoked or expired, while preserving legacy zero-grant fallback" do
      organization = create(:organization)
      home_company = create(:company, organization: organization)
      revoked_manager = create(:user, company: home_company, organization: organization, role: "manager")
      expired_accountant = create(:user, company: home_company, organization: organization, role: "accountant")
      legacy_manager = create(:user, company: home_company, organization: organization, role: "manager")

      home_grant = CompanyAssignment.create!(user: revoked_manager, company: home_company)
      expect(revoked_manager.reload.accessible_company_ids).to eq([ home_company.id ])
      home_grant.destroy!
      expect(revoked_manager.reload.explicit_company_assignments?).to be(true)
      expect(revoked_manager.accessible_company_ids).to eq([])
      expect(revoked_manager.can_access_company?(home_company.id)).to be(false)

      CompanyAssignment.create!(user: expired_accountant, company: home_company, expires_at: 1.minute.ago)
      expect(expired_accountant.reload.accessible_company_ids).to eq([])
      expect(expired_accountant.can_access_company?(home_company.id)).to be(false)

      expect(legacy_manager.explicit_company_assignments?).to be(false)
      expect(legacy_manager.accessible_company_ids).to eq([ home_company.id ])
      expect(legacy_manager.can_access_company?(home_company.id)).to be(true)
    end

    it "preserves legacy home-company fallback after a temporary practice-copy grant is deleted" do
      organization = create(:organization)
      home_company = create(:company, organization: organization)
      sandbox = create(
        :company,
        organization: organization,
        payroll_environment: "migration_rehearsal",
        migration_source_company: home_company,
        migration_rehearsal_status: "ready",
        test_workspace_purpose: "sandbox",
        test_workspace_expires_at: 1.day.from_now
      )
      staff = create(:user, company: home_company, organization: organization, role: "accountant")
      grant = create(:company_assignment, user: staff, company: sandbox, workspace_access_level: "operator", expires_at: 1.hour.from_now)

      expect(staff.reload.explicit_company_assignments?).to be(false)
      expect(staff.governed_by_explicit_assignments?).to be(false)
      expect(staff.accessible_company_ids).to eq([ sandbox.id ])

      grant.destroy!
      expect(staff.reload.explicit_company_assignments?).to be(false)
      expect(staff.governed_by_explicit_assignments?).to be(false)
      expect(staff.accessible_company_ids).to eq([ home_company.id ])
      expect(staff.can_access_company?(home_company.id)).to be(true)
    end

    it "restores home-company fallback when a temporary grant to a different operating company expires without home revocation" do
      organization = create(:organization)
      home_company = create(:company, organization: organization)
      other_company = create(:company, organization: organization)
      staff = create(:user, company: home_company, organization: organization, role: "accountant")
      grant = create(:company_assignment, user: staff, company: other_company, expires_at: 1.hour.from_now)

      expect(staff.reload.explicit_company_assignments?).to be(false)
      expect(staff.home_company_fallback_revoked?).to be(false)
      expect(staff.accessible_company_ids).to eq([ other_company.id ])

      grant.update!(expires_at: 1.minute.ago)
      expect(staff.reload.explicit_company_assignments?).to be(false)
      expect(staff.home_company_fallback_revoked?).to be(false)
      expect(staff.accessible_company_ids).to eq([ home_company.id ])
      expect(staff.can_access_company?(home_company.id)).to be(true)
      expect(staff.can_access_company?(other_company.id)).to be(false)
    end

    it "answers home-company access the same whether company assignments are preloaded or not" do
      organization = create(:organization)
      home_company = create(:company, organization: organization)
      other_company = create(:company, organization: organization)
      untouched = create(:user, company: home_company, organization: organization, role: "accountant")
      expired_home = create(:user, company: home_company, organization: organization, role: "accountant")
      expired_other = create(:user, company: home_company, organization: organization, role: "manager")
      CompanyAssignment.create!(user: expired_home, company: home_company, expires_at: 1.minute.ago)
      CompanyAssignment.create!(user: expired_other, company: other_company, expires_at: 1.minute.ago)

      [ untouched, expired_home, expired_other ].each do |user|
        fresh = User.find(user.id)
        preloaded = User.preload(:company_assignments).find(user.id)
        expect(preloaded.association(:company_assignments)).to be_loaded
        expect(preloaded.home_company_fallback_revoked?).to eq(fresh.home_company_fallback_revoked?)
        expect(preloaded.accessible_company_ids).to eq(fresh.accessible_company_ids)
        expect(preloaded.can_access_company?(home_company.id)).to eq(fresh.can_access_company?(home_company.id))
      end

      expect(User.preload(:company_assignments).find(untouched.id).accessible_company_ids).to eq([ home_company.id ])
      expect(User.preload(:company_assignments).find(expired_home.id).accessible_company_ids).to eq([])
      expect(User.preload(:company_assignments).find(expired_other.id).accessible_company_ids).to eq([ home_company.id ])
    end

    it "rejects users whose home company belongs to another organization" do
      company = create(:company)
      other_org = create(:organization)

      user = build(:user, company: company, organization: other_org)

      expect(user).not_to be_valid
      expect(user.errors[:company]).to include("must belong to the user's organization")
    end
  end

  describe "migration rehearsal access" do
    it "rejects a rehearsal as a client portal user's home company" do
      organization = create(:organization)
      rehearsal = build_stubbed(:company, organization: organization, payroll_environment: "migration_rehearsal")
      user = build(:user, company: rehearsal, organization: organization, role: "client")

      expect(user).not_to be_valid
      expect(user.errors[:company]).to include("requires a practice-only client login or payroll staff")
    end
  end

  describe "primary platform owner protection" do
    let(:company) { create(:company) }
    let!(:owner) do
      User.create!(
        company: company,
        organization: company.organization,
        email: User::PRIMARY_PLATFORM_OWNER_EMAIL,
        name: "Leon",
        role: "super_admin",
        active: true,
        platform_owner: true
      )
    end

    it "cannot be demoted, deactivated, unmarked, or destroyed through the model" do
      owner.assign_attributes(role: "admin", active: false, platform_owner: false)
      expect(owner).not_to be_valid
      expect(owner.errors.full_messages.join(" ")).to include("primary platform owner")

      owner.reload
      expect(owner.destroy).to be(false)
      expect(User.exists?(owner.id)).to be(true)
    end
  end

  describe "payroll access and session revocation" do
    let(:organization) { create(:organization) }
    let(:company) { create(:company, organization: organization) }

    it "requires both the user and regular user's organization to be active" do
      user = create(:user, company: company, organization: organization, role: "admin")

      expect(user.payroll_access_allowed?).to be(true)
      organization.update_columns(status: "inactive")
      user.reload
      expect(user.payroll_access_allowed?).to be(false)
      user.update_columns(active: false)
      expect(user.reload.payroll_access_allowed?).to be(false)
    end

    it "allows only an active super admin to recover an inactive organization" do
      user = create(:user, company: company, organization: organization, role: "super_admin")
      organization.update_columns(status: "inactive")

      expect(user.reload.payroll_access_allowed?).to be(true)
      user.update_columns(active: false)
      expect(user.reload.payroll_access_allowed?).to be(false)
    end

    it "disconnects existing cable sessions after deactivation commits" do
      user = create(:user, company: company, organization: organization)
      allow(PayrollAccess::RevocationDispatcher).to receive(:call)

      user.update!(active: false)

      expect(PayrollAccess::RevocationDispatcher).to have_received(:call).with(user)
    end

    it "does not disconnect sessions for unrelated user updates" do
      user = create(:user, company: company, organization: organization)
      allow(PayrollAccess::RevocationDispatcher).to receive(:call)

      user.update!(name: "Updated Name")

      expect(PayrollAccess::RevocationDispatcher).not_to have_received(:call)
    end
  end
end
