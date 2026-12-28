# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_signatures.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_lock.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_shared_guards.rb")].fetch(0)

# docs/certified-payroll/BUILD_PLAN.md CP-1.7. Runs inside one transaction
# that is rolled back: PostgreSQL DDL is transactional, so the schema is
# untouched afterwards.
RSpec.describe CreateCertifiedPayrollSignatures, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  # CP-1.8a's retention lock sits on the signatures: off first, on last.
  let(:retention) { AddCertifiedPayrollRetentionLock.new.tap { |m| m.verbose = false } }
  # CP-1.8a PR B's shared-table guards go off before it and come back after.
  let(:retention_shared) { AddCertifiedPayrollRetentionSharedGuards.new.tap { |m| m.verbose = false } }
  let(:tables) { [ described_class::OFFICIALS.to_s, described_class::SIGNATURES.to_s ] }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") do
        connection.execute("SET LOCAL lock_timeout = '5s'")
        connection.execute("LOCK TABLE #{(described_class::ROLLBACK_LOCK_ORDER + AddCertifiedPayrollRetentionLock::ROLLBACK_LOCK_ORDER + AddCertifiedPayrollRetentionSharedGuards::ROLLBACK_LOCK_ORDER).uniq.join(', ')} IN ACCESS EXCLUSIVE MODE")
        yield
      end
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    [ CertifiedPayrollSignature, CertifiedPayrollCertifyingOfficial, CertifiedPayrollReport ].each(&:reset_column_information)
  end

  def exists?(table)
    connection.select_value("SELECT to_regclass(#{connection.quote(table)}) IS NOT NULL")
  end

  def report_guard_requires_signature?
    connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = #{connection.quote(CertifiedPayrollReportGuards::TRIGGER_FUNCTION_NAME)}")
      .include?("certified_report_unsigned")
  end

  it "rolls back to the CP-1.5 report guard and comes back with both tables, their policies and guards" do
    rolled_back do
      expect(report_guard_requires_signature?).to be(true)
      retention_shared.down
      retention.down
      migration.down
      expect(tables.map { |table| exists?(table) }).to eq([ false, false ])
      expect(report_guard_requires_signature?).to be(false)

      migration.up
      retention.up
      retention_shared.up
      expect(tables.map { |table| exists?(table) }).to eq([ true, true ])
      expect(report_guard_requires_signature?).to be(true)
      tables.each do |table|
        expect(connection.select_values("SELECT policyname FROM pg_policies WHERE schemaname = current_schema() AND tablename = #{connection.quote(table)}"))
          .to eq([ "company_isolation" ])
      end
      expect(connection.select_values(<<~SQL)).to contain_exactly(
        SELECT t.tgname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
        WHERE c.relname IN ('certified_payroll_certifying_officials', 'certified_payroll_signatures') AND NOT t.tgisinternal
      SQL
        "certified_payroll_certifying_officials_guard", "certified_payroll_certifying_officials_no_truncate",
        "certified_payroll_signatures_guard", "certified_payroll_signatures_no_truncate",
        "certified_payroll_signatures_retention_lock", "certified_payroll_signatures_retention_no_truncate")
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back once a signature exists" do
    rolled_back do
      company = create(:company, demo: true)
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor)
      report = raw_certified_report!(company: company, project: project, actor: actor)
      report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
      raw_signature!(report: report, official: designate_official!(company, actor))

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /must be retained.*roll forward.*close the payroll\.certified_payroll module switch/m)
    end
  end

  it "registers both tables as directly company-protected (EXPECT_RLS EXPECTED_PAYROLL_RLS_TABLES)" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(*tables)
    tables.each { |table| expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table) }
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
  end
end
