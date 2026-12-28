# frozen_string_literal: true

require "rails_helper"
require Dir[Rails.root.join("db/migrate/*_create_certified_payroll_time_entries.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_create_payroll_item_certified_lines.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_lock.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_shared_guards.rb")].fetch(0)

# Runs inside one transaction that is rolled back: PostgreSQL DDL is
# transactional, so the schema is untouched afterwards. The spec isn't
# transactional itself, so every record it needs is created inside the
# rolled-back block.
RSpec.describe CreateCertifiedPayrollTimeEntries, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  # CP-1.3a's certified lines and their guards sit on these tables, so they roll back first and come back last.
  let(:certified_lines) { CreatePayrollItemCertifiedLines.new.tap { |m| m.verbose = false } }
  # CP-1.8a's retention lock sits on this table: off first, on last.
  let(:retention) { AddCertifiedPayrollRetentionLock.new.tap { |m| m.verbose = false } }
  # CP-1.8a PR B's shared-table guards go off before it and come back after.
  let(:retention_shared) { AddCertifiedPayrollRetentionSharedGuards.new.tap { |m| m.verbose = false } }
  let(:table) { described_class::TABLE.to_s }

  def rolled_back
    ApplicationRecord.transaction do
      TenantScope.as_system(reason: "Migration spec") { yield }
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
    CertifiedPayrollTimeEntry.reset_column_information
  end

  def table_exists?
    connection.select_value("SELECT to_regclass(#{connection.quote(table)}) IS NOT NULL")
  end

  it "rolls back cleanly and comes back with its table, company policy and lock guard" do
    rolled_back do
      retention_shared.down
      retention.down
      certified_lines.down
      migration.down
      expect(table_exists?).to be(false)
      expect(connection.select_value("SELECT to_regproc(#{connection.quote(CertifiedPayrollGuards::TIME_ENTRY_TRIGGER_FUNCTION_NAME)}) IS NOT NULL")).to be(false)

      migration.up
      certified_lines.up
      retention.up
      retention_shared.up
      expect(table_exists?).to be(true)
      expect(connection.select_values("SELECT policyname FROM pg_policies WHERE schemaname = current_schema() AND tablename = #{connection.quote(table)}"))
        .to eq([ "company_isolation" ])
      triggers = %w[
        certified_payroll_time_entries_guard certified_payroll_time_entries_no_truncate
        certified_payroll_time_entries_retention_lock certified_payroll_time_entries_retention_no_truncate
      ]
      expect(connection.select_values(<<~SQL)).to match_array(triggers)
        SELECT t.tgname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid WHERE c.relname = #{connection.quote(table)} AND NOT t.tgisinternal
      SQL
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back once an hours entry exists" do
    rolled_back do
      company = create(:company)
      actor = create(:user, company: company)
      employee = create(:employee, company: company)
      period = create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19))
      CertifiedPayrollTimeEntry.create!(company: company, pay_period: period, employee: employee, work_date: Date.new(2026, 6, 8),
        workweek_started_on: Date.new(2026, 6, 7), sequence_in_day: 1, hours_worked: 8, source_type: "manual_entry", entered_by: actor)

      expect { connection.transaction(requires_new: true) { migration.down } }
        .to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    end
  end
end
