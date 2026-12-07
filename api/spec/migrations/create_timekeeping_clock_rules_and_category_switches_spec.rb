# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261208060000_create_timekeeping_clock_rules_and_category_switches")

RSpec.describe CreateTimekeepingClockRulesAndCategorySwitches do
  let(:migration) { described_class.new }

  def intact?(connection)
    described_class::TABLES.all? { |table| connection.table_exists?(table) } &&
      connection.select_value("SELECT count(*) FROM pg_trigger WHERE tgname = 'timekeeping_work_category_switches_insert_guard'").to_i == 1 &&
      connection.select_value("SELECT count(*) FROM pg_trigger WHERE tgname = 'timekeeping_clock_rules_retained'").to_i == 1
  end

  it "rolls back on an empty database and comes back up with its guards and RLS policies" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
        described_class::TABLES.each { |table| expect(connection.table_exists?(table)).to be(false) }
        expect(connection.select_value("SELECT count(*) FROM pg_proc WHERE proname = 'guard_timekeeping_work_category_switch_insert'").to_i).to eq(0)

        migration.suppress_messages { migration.up }
        expect(intact?(connection)).to be(true)
        rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
        forced = connection.select_rows(<<~SQL).to_h
          SELECT relname, relforcerowsecurity FROM pg_class
          WHERE relname IN (#{described_class::TABLES.map { |table| connection.quote(table) }.join(', ')})
            AND relnamespace = current_schema()::regnamespace
        SQL
        expect(forced.values.uniq).to eq([ rls_enforced ])
        described_class::TABLES.each do |table|
          expect(connection.select_value("SELECT count(*) FROM pg_policies WHERE tablename = #{connection.quote(table)}").to_i).to be >= 1
        end
        raise ActiveRecord::Rollback
      end
      expect(intact?(connection)).to be(true)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "ties a switch's account link to its own employee, company and acting user, and lets a manual recovery leave it empty" do
    ApplicationRecord.with_connection do |connection|
      foreign_key = connection.foreign_keys(:timekeeping_work_category_switches).find { |fk| fk.name == "fk_tk_category_switches_employee_account_link" }
      expect(foreign_key.to_table).to eq("employee_account_links")
      expect(foreign_key.column).to eq(%w[employee_account_link_id employee_id company_id actor_user_id])
      expect(foreign_key.primary_key).to eq(%w[id employee_id company_id user_id])
      expect(foreign_key.on_delete).to eq(:restrict)
      expect(connection.foreign_keys(:timekeeping_work_category_switches).map(&:to_table)).to include("employee_account_links").once
      expect(connection.columns(:timekeeping_work_category_switches).find { |column| column.name == "employee_account_link_id" }.null).to be(true)
    end
  end

  it "refuses to roll back while a company's clock rules are retained" do
    company = demo_company_for(create(:organization), "clock-rules-rollback")
    TenantScope.with_company(company.id) { TimekeepingClockRule.create!(company: company, schedule_required: true) }

    ApplicationRecord.with_connection do |connection|
      expect do
        ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(intact?(connection)).to be(true)
    end
  end
end
