# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_projects_and_classifications.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_wage_determinations_and_rates.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_time_entries.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_create_payroll_item_certified_lines.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_reports.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_signatures.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_lock.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_portal_mappings.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_shared_guards.rb")].fetch(0)

# Runs inside one transaction that is rolled back: PostgreSQL DDL is
# transactional, so the schema is untouched afterwards.
RSpec.describe CreateCertifiedPayrollProjectsAndClassifications, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  # The wage determination tables (CP-0.4) reference the layers, so they roll back first and come back last.
  let(:wage_determinations) { CreateCertifiedPayrollWageDeterminationsAndRates.new.tap { |m| m.verbose = false } }
  let(:time_entries) { CreateCertifiedPayrollTimeEntries.new.tap { |m| m.verbose = false } }
  let(:certified_lines) { CreatePayrollItemCertifiedLines.new.tap { |m| m.verbose = false } }
  # CP-1.5's weekly reports reference the projects, so they roll back first and come back last.
  let(:reports) { CreateCertifiedPayrollReports.new.tap { |m| m.verbose = false } }
  # CP-1.7's officials and signatures reference the reports, so they roll back before them and come back after.
  let(:signatures) { CreateCertifiedPayrollSignatures.new.tap { |m| m.verbose = false } }
  # CP-1.8a's retention lock sits on the projects and every later certified table: off first, on last.
  let(:retention) { AddCertifiedPayrollRetentionLock.new.tap { |m| m.verbose = false } }
  # CP-2.2's portal mappings reference the projects too.
  let(:portal_mappings) { CreateCertifiedPayrollPortalMappings.new.tap { |m| m.verbose = false } }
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
    [ CertifiedPayrollProject, CertifiedPayrollProjectRegime, CertifiedPayrollClassification ].each(&:reset_column_information)
  end

  def table_exists?(name)
    connection.select_value("SELECT to_regclass(#{connection.quote(name)}) IS NOT NULL")
  end

  def policies(table)
    connection.select_values("SELECT policyname FROM pg_policies WHERE schemaname = current_schema() AND tablename = #{connection.quote(table)}")
  end

  it "rolls back cleanly and comes back with its tables, company policies and guards" do
    rolled_back do
      retention_shared.down
      retention.down
      portal_mappings.down
      signatures.down
      reports.down
      certified_lines.down
      time_entries.down
      wage_determinations.down
      migration.down
      tables.each { |table| expect(table_exists?(table)).to be(false) }
      CertifiedPayrollGuards::PROJECT_TRIGGER_FUNCTION_NAMES.each do |name|
        expect(connection.select_value("SELECT to_regproc(#{connection.quote(name)}) IS NOT NULL")).to be(false)
      end

      migration.up
      wage_determinations.up
      time_entries.up
      certified_lines.up
      reports.up
      signatures.up
      portal_mappings.up
      retention.up
      retention_shared.up
      tables.each do |table|
        expect(table_exists?(table)).to be(true)
        expect(policies(table)).to eq([ "company_isolation" ])
      end
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back once any project, layer or classification exists" do
    rolled_back do
      # Not transactional, so every record is created inside the rolled-back block.
      company = create(:company)
      actor = create(:user, company: company)
      CertifiedPayrollClassification.create!(company: company, code: "C", name: "C", created_by: actor)
      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    end
  end
end
