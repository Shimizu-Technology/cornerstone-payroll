# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205120300_add_explicit_company_assignments_to_users")

RSpec.describe AddExplicitCompanyAssignmentsToUsers do
  let(:migration) { described_class.new }

  after do
    ApplicationRecord.connection.clear_cache!
    User.reset_column_information
  end

  it "rolls back cleanly when every flagged user still has an assignment row and restores backfill on re-up" do
    organization = create(:organization)
    company = create(:company, organization: organization)
    assigned_user = create(:user, company: company, organization: organization, role: "manager")
    legacy_user = create(:user, company: company, organization: organization, role: "manager")
    CompanyAssignment.create!(user: assigned_user, company: company)

    expect(assigned_user.reload.explicit_company_assignments?).to be(true)
    expect(legacy_user.reload.explicit_company_assignments?).to be(false)

    ApplicationRecord.transaction(requires_new: true) do
      migration.suppress_messages { migration.down }
      User.reset_column_information
      expect(User.column_names).not_to include("explicit_company_assignments")

      migration.suppress_messages { migration.up }
      User.reset_column_information
      expect(User.column_names).to include("explicit_company_assignments")
      expect(User.find(assigned_user.id).explicit_company_assignments?).to be(true)
      expect(User.find(legacy_user.id).explicit_company_assignments?).to be(false)
    end
  end

  it "refuses rolling back when any flagged user has had their last assignment deleted" do
    organization = create(:organization)
    company = create(:company, organization: organization)
    revoked_user = create(:user, company: company, organization: organization, role: "manager")
    assignment = CompanyAssignment.create!(user: revoked_user, company: company)
    assignment.destroy!

    expect(revoked_user.reload.explicit_company_assignments?).to be(true)
    expect(revoked_user.company_assignments).to be_empty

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
