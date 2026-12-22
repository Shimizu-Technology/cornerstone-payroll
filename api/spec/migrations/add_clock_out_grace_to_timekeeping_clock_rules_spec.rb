# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261222100000_add_clock_out_grace_to_timekeeping_clock_rules")

RSpec.describe AddClockOutGraceToTimekeepingClockRules do
  let(:migration) { described_class.new }

  def grace_column?(connection)
    connection.column_exists?(:timekeeping_clock_rules, :auto_approve_clock_out_grace_minutes)
  end

  def rls_state(connection)
    connection.select_one(<<~SQL)
      SELECT relrowsecurity, relforcerowsecurity,
        (SELECT count(*) FROM pg_policies WHERE tablename = 'timekeeping_clock_rules') AS policies
      FROM pg_class WHERE relname = 'timekeeping_clock_rules' AND relnamespace = current_schema()::regnamespace
    SQL
  end

  it "rolls back and comes up again, repeatably, leaving the table's row security and policies as they were" do
    ApplicationRecord.with_connection do |connection|
      before = rls_state(connection)
      expect(before["policies"].to_i).to be >= 1
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
        expect(grace_column?(connection)).to be(false)
        migration.suppress_messages { migration.down }

        migration.suppress_messages { migration.up }
        migration.suppress_messages { migration.up }
        expect(grace_column?(connection)).to be(true)
        expect(connection.check_constraints(:timekeeping_clock_rules).map(&:name)).to include("tk_clock_rules_clock_out_grace_check")
        expect(rls_state(connection)).to eq(before)
        raise ActiveRecord::Rollback
      end
      expect(grace_column?(connection)).to be(true)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "has Postgres refuse a grace outside 0 to 30 minutes" do
    company = demo_company_for(create(:organization), "clock-out-grace-check")
    TenantScope.with_company(company.id) do
      rule = TimekeepingClockRule.create!(company: company, auto_approve_clock_out_grace_minutes: 30)
      expect { rule.update_columns(auto_approve_clock_out_grace_minutes: 31) }.to raise_error(ActiveRecord::StatementInvalid, /clock_out_grace/)
    end
  end

  it "refuses to roll back while a company has a grace saved" do
    company = demo_company_for(create(:organization), "clock-out-grace-rollback")
    TenantScope.with_company(company.id) do
      TimekeepingClockRule.create!(company: company, auto_approve_clock_out_grace_minutes: 5)
    end
    ApplicationRecord.with_connection do |connection|
      expect do
        ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /clock-out grace/)
      expect(grace_column?(connection)).to be(true)
    end
  end
end
