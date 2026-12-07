# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207010000_create_timekeeping_time_only_tables")

RSpec.describe "Timekeeping time-only rollback" do
  let(:company) do
    create(:company, name: "Time-only Rollback Client")
  end
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:contributor) { create(:user, role: :portal_employee, organization: company.organization, company: company) }
  let(:migration) { CreateTimekeepingTimeOnlyTables.new }

  def roll_back!
    ApplicationRecord.transaction(requires_new: true) do
      migration.suppress_messages { migration.down }
      yield if block_given?
      raise ActiveRecord::Rollback
    end
  end

  it "rolls back on an empty database" do
    ApplicationRecord.with_connection do |connection|
      roll_back! do
        expect(connection.table_exists?(:timekeeping_time_only_grants)).to be(false)
        expect(connection.table_exists?(:timekeeping_time_only_entries)).to be(false)
      end
      expect(connection.table_exists?(:timekeeping_time_only_grants)).to be(true)
    end
  end

  it "refuses to drop retained grants" do
    TenantScope.with_company(company.id) do
      TimekeepingTimeOnlyGrant.create!(company: company, user: contributor, status: "active", grant_reason: "Costing",
        granted_by_user: admin, granted_at: Time.current)
    end

    expect { roll_back! }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    ApplicationRecord.with_connection do |connection|
      expect(connection.table_exists?(:timekeeping_time_only_grants)).to be(true)
    end
  end
end
