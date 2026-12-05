# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205120300_add_explicit_company_assignments_to_users")

RSpec.describe AddExplicitCompanyAssignmentsToUsers do
  let(:migration) { described_class.new }

  after do
    ApplicationRecord.connection.clear_cache!
    User.reset_column_information
  end

  it "rolls back cleanly when every flagged user still has a home operating assignment row and restores home operating-only backfill on re-up" do
    organization = create(:organization)
    company = create(:company, organization: organization)
    other_company = create(:company, organization: organization)
    sandbox = create(
      :company,
      organization: organization,
      payroll_environment: "migration_rehearsal",
      migration_source_company: company,
      migration_rehearsal_status: "ready",
      test_workspace_purpose: "sandbox",
      test_workspace_expires_at: 1.day.from_now
    )
    assigned_user = create(:user, company: company, organization: organization, role: "manager")
    other_company_only_user = create(:user, company: company, organization: organization, role: "accountant")
    sandbox_only_user = create(:user, company: company, organization: organization, role: "accountant")
    legacy_user = create(:user, company: company, organization: organization, role: "manager")
    CompanyAssignment.create!(user: assigned_user, company: company)
    CompanyAssignment.create!(user: other_company_only_user, company: other_company)
    CompanyAssignment.create!(user: sandbox_only_user, company: sandbox, workspace_access_level: "operator")

    expect(assigned_user.reload.explicit_company_assignments?).to be(true)
    expect(other_company_only_user.reload.explicit_company_assignments?).to be(false)
    expect(sandbox_only_user.reload.explicit_company_assignments?).to be(false)
    expect(legacy_user.reload.explicit_company_assignments?).to be(false)

    ApplicationRecord.transaction(requires_new: true) do
      migration.suppress_messages { migration.down }
      User.reset_column_information
      expect(User.column_names).not_to include("explicit_company_assignments")

      migration.suppress_messages { migration.up }
      User.reset_column_information
      expect(User.column_names).to include("explicit_company_assignments")
      expect(User.find(assigned_user.id).explicit_company_assignments?).to be(true)
      expect(User.find(other_company_only_user.id).explicit_company_assignments?).to be(false)
      expect(User.find(sandbox_only_user.id).explicit_company_assignments?).to be(false)
      expect(User.find(legacy_user.id).explicit_company_assignments?).to be(false)
    end
  end

  it "refuses rolling back when any flagged user has no remaining home operating assignment even if practice-copy or other-company grants remain" do
    organization = create(:organization)
    company = create(:company, organization: organization)
    other_company = create(:company, organization: organization)
    sandbox = create(
      :company,
      organization: organization,
      payroll_environment: "migration_rehearsal",
      migration_source_company: company,
      migration_rehearsal_status: "ready",
      test_workspace_purpose: "sandbox",
      test_workspace_expires_at: 1.day.from_now
    )
    revoked_user = create(:user, company: company, organization: organization, role: "manager")
    assignment = CompanyAssignment.create!(user: revoked_user, company: company)
    CompanyAssignment.create!(user: revoked_user, company: other_company)
    CompanyAssignment.create!(user: revoked_user, company: sandbox, workspace_access_level: "operator")
    assignment.destroy!

    expect(revoked_user.reload.explicit_company_assignments?).to be(true)
    expect(revoked_user.company_assignments.where(company_id: company.id)).to be_empty

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
      end
    end.to raise_error(ActiveRecord::IrreversibleMigration, /revoked explicit company assignments/)

    User.reset_column_information
    expect(User.column_names).to include("explicit_company_assignments")
    expect(User.find(revoked_user.id).explicit_company_assignments?).to be(true)
  end
end
