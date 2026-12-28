# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_lock.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_shared_guards.rb")].fetch(0)

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a. Runs inside one transaction
# that is rolled back: PostgreSQL DDL is transactional, so the schema is
# untouched afterwards.
RSpec.describe AddCertifiedPayrollRetentionLock, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  # PR B's shared-table guards depend on this lock: off first, on last.
  let(:shared) { AddCertifiedPayrollRetentionSharedGuards.new.tap { |m| m.verbose = false } }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") do
        connection.execute("SET LOCAL lock_timeout = '5s'")
        connection.execute("LOCK TABLE #{(described_class::ROLLBACK_LOCK_ORDER + AddCertifiedPayrollRetentionSharedGuards::ROLLBACK_LOCK_ORDER).uniq.join(', ')} IN ACCESS EXCLUSIVE MODE")
        yield
      end
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    [ CertifiedPayrollProject, CertifiedPayrollReport ].each(&:reset_column_information)
  end

  def column?(table)
    connection.column_exists?(table, :retention_locked_until)
  end

  def retention_triggers
    connection.select_values(<<~SQL)
      SELECT t.tgname FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
      WHERE NOT t.tgisinternal AND p.proname IN (#{CertifiedPayrollRetentionGuards::FUNCTION_NAMES.map { |name| connection.quote(name) }.join(', ')})
    SQL
  end

  it "rolls back to the never-delete guards and comes back with the dates, the lock and the held-key check" do
    rolled_back do
      shared.down
      migration.down
      expect([ column?(:certified_payroll_projects), column?(:certified_payroll_reports) ]).to eq([ false, false ])
      expect(retention_triggers).to be_empty
      expect(described_class::ROLLBACK_LOCK_ORDER.first).to eq(:pay_periods)
      expect(connection.select_value("SELECT to_regproc('certified_payroll_storage_key_held')")).to be_nil
      expect(connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = 'protect_certified_payroll_reports'")).not_to include("RETURN OLD")

      migration.up
      expect([ column?(:certified_payroll_projects), column?(:certified_payroll_reports) ]).to eq([ true, true ])
      # 4 date triggers on reports and projects, the pay date refresh on pay_periods, and a lock and truncate trigger per table.
      expect(retention_triggers.size).to eq(5 + (2 * CertifiedPayrollRetentionGuards::RETAINED_TABLES.size))
      expect(retention_triggers).to include(CertifiedPayrollRetentionGuards::PAY_PERIOD_TRIGGER)
      expect(connection.select_value(<<~SQL)).to be(false)
        SELECT EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_proc p ON p.oid = t.tgfoid
          WHERE c.relname = 'payroll_items' AND p.proname IN (#{CertifiedPayrollRetentionGuards::FUNCTION_NAMES.map { |name| connection.quote(name) }.join(', ')}))
      SQL
      shared.up
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "backfills the dates of rows already there" do
    rolled_back do
      company = create(:company, demo: true)
      actor = create(:user, company: company)
      shared.down
      migration.down
      CertifiedPayrollProject.reset_column_information
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor,
        prime_contract_completed_on: Date.new(2027, 3, 1))

      migration.up
      expect(connection.select_value("SELECT retention_locked_until FROM certified_payroll_projects WHERE id = #{project.id}").to_s).to eq("2030-03-01")
    end
  end

  it "refuses to roll back once a record under the lock exists" do
    rolled_back do
      company = create(:company, demo: true)
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      raw_certified_report!(company: company, project: project, actor: actor)

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /retention lock must be kept|must be kept.*roll forward/m)
    end
  end

  it "adds no table, so the RLS registry is unchanged" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("certified_payroll_projects", "certified_payroll_reports")
    expect(connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'certified_payroll_reports'::regclass"))
      .to eq(connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'certified_payroll_signatures'::regclass"))
  end
end
