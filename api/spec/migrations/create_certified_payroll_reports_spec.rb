# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_reports.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_signatures.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_lock.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_shared_guards.rb")].fetch(0)

# Runs inside one transaction that is rolled back: PostgreSQL DDL is
# transactional, so the schema is untouched afterwards.
RSpec.describe CreateCertifiedPayrollReports, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  # CP-1.7's signature tables point at reports, so they come off first and go back on last.
  let(:signatures_migration) { CreateCertifiedPayrollSignatures.new.tap { |m| m.verbose = false } }
  # CP-1.8a's retention lock sits on reports and signatures: off first, on last.
  let(:retention_migration) { AddCertifiedPayrollRetentionLock.new.tap { |m| m.verbose = false } }
  # CP-1.8a PR B's shared-table guards go off before it and come back after.
  let(:retention_migration_shared) { AddCertifiedPayrollRetentionSharedGuards.new.tap { |m| m.verbose = false } }
  let(:table) { described_class::TABLE.to_s }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") do
        connection.execute("SET LOCAL lock_timeout = '5s'")
        connection.execute("LOCK TABLE #{(described_class::ROLLBACK_LOCK_ORDER + CreateCertifiedPayrollSignatures::ROLLBACK_LOCK_ORDER + AddCertifiedPayrollRetentionLock::ROLLBACK_LOCK_ORDER + AddCertifiedPayrollRetentionSharedGuards::ROLLBACK_LOCK_ORDER).uniq.join(', ')} IN ACCESS EXCLUSIVE MODE")
        yield
      end
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    CertifiedPayrollReport.reset_column_information
  end

  def table_exists?
    connection.select_value("SELECT to_regclass(#{connection.quote(table)}) IS NOT NULL")
  end

  it "rolls back cleanly and comes back with its table, company policy and guards" do
    rolled_back do
      retention_migration_shared.down
      retention_migration.down
      signatures_migration.down
      migration.down
      expect(table_exists?).to be(false)
      expect(connection.select_value("SELECT to_regproc(#{connection.quote(CertifiedPayrollReportGuards::TRIGGER_FUNCTION_NAME)}) IS NOT NULL")).to be(false)

      migration.up
      signatures_migration.up
      retention_migration.up
      retention_migration_shared.up
      expect(table_exists?).to be(true)
      expect(connection.select_values("SELECT policyname FROM pg_policies WHERE schemaname = current_schema() AND tablename = #{connection.quote(table)}"))
        .to eq([ "company_isolation" ])
      triggers = %w[
        certified_payroll_reports_guard certified_payroll_reports_no_truncate certified_payroll_reports_retention_date
        certified_payroll_reports_retention_refresh certified_payroll_reports_retention_lock certified_payroll_reports_retention_no_truncate
      ]
      expect(connection.select_values(<<~SQL)).to match_array(triggers)
        SELECT t.tgname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid WHERE c.relname = #{connection.quote(table)} AND NOT t.tgisinternal
      SQL
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back once a report exists" do
    rolled_back do
      company = create(:company, demo: true)
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      raw_certified_report!(company: company, project: project, actor: actor)

      signatures_migration.down
      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    end
  end

  it "registers the table as directly company-protected (EXPECT_RLS EXPECTED_PAYROLL_RLS_TABLES)" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
  end
end
