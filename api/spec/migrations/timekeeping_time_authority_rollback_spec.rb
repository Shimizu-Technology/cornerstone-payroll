# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261211060000_create_timekeeping_time_authority_boundaries")

RSpec.describe "Native-time switch dates rollback" do
  let(:company) { create(:company, name: "Switch Dates Rollback Client") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:migration) { CreateTimekeepingTimeAuthorityBoundaries.new }

  def roll_back!
    ApplicationRecord.transaction(requires_new: true) do
      migration.suppress_messages { migration.down }
      yield if block_given?
      raise ActiveRecord::Rollback
    end
  end

  it "rolls back on an empty database and comes back up with RLS and the refresh trail column" do
    ApplicationRecord.with_connection do |connection|
      roll_back! do
        expect(connection.table_exists?(:timekeeping_time_authority_boundaries)).to be(false)
        expect(connection.column_exists?(:work_hour_imports, :reconciliation)).to be(false)
        migration.suppress_messages { migration.up }
        expect(connection.table_exists?(:timekeeping_time_authority_boundaries)).to be(true)
        expect(connection.column_exists?(:work_hour_imports, :reconciliation)).to be(true)
        forced = connection.select_value(<<~SQL)
          SELECT relforcerowsecurity FROM pg_class
          WHERE relname = 'timekeeping_time_authority_boundaries' AND relnamespace = current_schema()::regnamespace
        SQL
        rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
        expect(forced).to eq(rls_enforced)
        expect(connection.select_value("SELECT count(*) FROM pg_policies WHERE tablename = 'timekeeping_time_authority_boundaries'").to_i).to be >= 1
      end
      expect(connection.table_exists?(:timekeeping_time_authority_boundaries)).to be(true)
    end
  end

  it "refuses to drop recorded switch dates" do
    TenantScope.with_company(company.id) do
      TimekeepingTimeAuthorityBoundary.create!(company: company, subject_kind: "company", effective_on: Date.new(2026, 12, 16),
                                               reason: "First native period", set_by_user: admin)
    end

    expect { roll_back! }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    ApplicationRecord.with_connection do |connection|
      expect(connection.table_exists?(:timekeeping_time_authority_boundaries)).to be(true)
    end
  end
end
