# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_wage_determinations_and_rates.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_create_payroll_item_certified_lines.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_lock.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_shared_guards.rb")].fetch(0)

# Runs inside one transaction that is rolled back: PostgreSQL DDL is
# transactional, so the schema is untouched afterwards. The spec isn't
# transactional itself, so every record it needs is created inside the
# rolled-back block.
RSpec.describe CreateCertifiedPayrollWageDeterminationsAndRates, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  # CP-1.3a's certified lines and their guards sit on these tables, so they roll back first and come back last.
  let(:certified_lines) { CreatePayrollItemCertifiedLines.new.tap { |m| m.verbose = false } }
  # CP-1.8a's retention lock sits on this table: off first, on last.
  let(:retention) { AddCertifiedPayrollRetentionLock.new.tap { |m| m.verbose = false } }
  # CP-1.8a PR B's shared-table guards go off before it and come back after.
  let(:retention_shared) { AddCertifiedPayrollRetentionSharedGuards.new.tap { |m| m.verbose = false } }
  let(:tables) { described_class::TABLES.map(&:to_s) }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") { yield }
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    [ CertifiedPayrollProjectRegime, CertifiedPayrollWageDetermination, CertifiedPayrollWdRate ].each(&:reset_column_information)
  end

  def table_exists?(name)
    connection.select_value("SELECT to_regclass(#{connection.quote(name)}) IS NOT NULL")
  end

  def policies(table)
    connection.select_values("SELECT policyname FROM pg_policies WHERE schemaname = current_schema() AND tablename = #{connection.quote(table)}")
  end

  def trigger_exists?(name, table)
    connection.select_value(<<~SQL)
      SELECT EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid WHERE t.tgname = #{connection.quote(name)} AND c.relname = #{connection.quote(table)})
    SQL
  end

  it "rolls back cleanly and comes back with its tables, company policies, guards and the layer date guard" do
    rolled_back do
      retention_shared.down
      retention.down
      certified_lines.down
      migration.down
      tables.each { |table| expect(table_exists?(table)).to be(false) }
      CertifiedPayrollGuards::WD_TRIGGER_FUNCTION_NAMES.each do |name|
        expect(connection.select_value("SELECT to_regproc(#{connection.quote(name)}) IS NOT NULL")).to be(false)
      end
      expect(trigger_exists?(CertifiedPayrollGuards::REGIME_COVERAGE_TRIGGER, "certified_payroll_project_regimes")).to be(false)
      expect(connection.index_name_exists?(:certified_payroll_project_regimes, described_class::REGIME_KEY_INDEX)).to be(false)

      migration.up
      certified_lines.up
      retention.up
      retention_shared.up
      tables.each do |table|
        expect(table_exists?(table)).to be(true)
        expect(policies(table)).to eq([ "company_isolation" ])
      end
      expect(trigger_exists?(CertifiedPayrollGuards::REGIME_COVERAGE_TRIGGER, "certified_payroll_project_regimes")).to be(true)
      expect(connection.index_name_exists?(:certified_payroll_project_regimes, described_class::REGIME_KEY_INDEX)).to be(true)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back once a wage determination or a rate exists" do
    rolled_back do
      company = create(:company)
      actor = create(:user, company: company)
      project = CertifiedPayrollProject.create!(company: company, code: "P", name: "P", contractor_role: "prime", created_by: actor)
      layer = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1), created_by: actor)
      CertifiedPayrollWageDetermination.create!(company: company, project: project, project_regime: layer, wd_number: "GU1", modification_number: "0",
        wd_source_type: "sam_dba", effective_on: Date.new(2026, 1, 2), created_by: actor)

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    end
  end

  it "lets the layers' own migration come back only after this one is rolled back" do
    rolled_back do
      expect { connection.transaction(requires_new: true) { connection.drop_table(:certified_payroll_project_regimes) } }
        .to raise_error(ActiveRecord::StatementInvalid, /certified_payroll_wage_determinations/)
    end
  end
end
