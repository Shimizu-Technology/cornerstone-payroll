# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207160000_create_timekeeping_work_lines")

RSpec.describe "Timekeeping work lines rollback" do
  let(:company) { create(:company, name: "Work Lines Rollback Client") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:migration) { CreateTimekeepingWorkLines.new }

  def roll_back!
    ApplicationRecord.transaction(requires_new: true) do
      migration.suppress_messages { migration.down }
      yield if block_given?
      raise ActiveRecord::Rollback
    end
  end

  it "rolls back on an empty database and comes back up" do
    ApplicationRecord.with_connection do |connection|
      roll_back! do
        CreateTimekeepingWorkLines::TABLES.each { |table| expect(connection.table_exists?(table)).to be(false) }
        migration.suppress_messages { migration.up }
        CreateTimekeepingWorkLines::TABLES.each { |table| expect(connection.table_exists?(table)).to be(true) }
        forced = connection.select_rows(<<~SQL).to_h
          SELECT relname, relforcerowsecurity FROM pg_class
          WHERE relname IN (#{CreateTimekeepingWorkLines::TABLES.map { |table| connection.quote(table) }.join(', ')})
            AND relnamespace = current_schema()::regnamespace
        SQL
        rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
        expect(forced.values.uniq).to eq([ rls_enforced ])
        expect(connection.select_value("SELECT count(*) FROM pg_policies WHERE tablename = 'timekeeping_work_lines'").to_i).to be >= 1
      end
      expect(connection.table_exists?(:timekeeping_work_lines)).to be(true)
    end
  end

  it "refuses to drop retained required-detail settings" do
    TenantScope.with_company(company.id) do
      TimekeepingWorkDetailSetting.create!(company: company, required_from: Date.new(2026, 12, 1), task_required: true, version: 1,
        updated_by_user: admin)
    end

    expect { roll_back! }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    ApplicationRecord.with_connection do |connection|
      expect(connection.table_exists?(:timekeeping_work_detail_settings)).to be(true)
    end
  end
end
