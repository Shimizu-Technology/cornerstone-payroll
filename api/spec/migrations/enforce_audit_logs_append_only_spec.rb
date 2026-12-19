# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206140000_enforce_audit_logs_append_only")

RSpec.describe EnforceAuditLogsAppendOnly, :ddl do
  self.use_transactional_tests = false

  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:connection) { ApplicationRecord.connection }

  def run_transactional(direction)
    ApplicationRecord.transaction { migration.public_send(direction) }
  end

  def trigger_names
    connection.select_values(<<~SQL)
      SELECT t.tgname FROM pg_trigger t
      JOIN pg_class c ON c.oid = t.tgrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND c.relname = 'audit_logs' AND NOT t.tgisinternal
      ORDER BY t.tgname
    SQL
  end

  def function_names
    connection.select_values(<<~SQL)
      SELECT p.proname FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = current_schema()
        AND p.proname IN ('protect_audit_logs_append_only', 'rehome_company_audit_logs')
      ORDER BY p.proname
    SQL
  end

  def table_privilege?(role, privilege)
    connection.select_value(
      "SELECT has_table_privilege(#{connection.quote(role)}, to_regclass('audit_logs'), #{connection.quote(privilege)})"
    )
  end

  def function_privilege?(role)
    connection.select_value(
      "SELECT has_function_privilege(#{connection.quote(role)}, to_regprocedure('#{RlsDatabase::REHOME_AUDIT_LOGS}'), 'EXECUTE')"
    )
  end

  it "rolls down cleanly and restores triggers, functions, and DatabaseIntegrity on up" do
    expect(trigger_names).to include("audit_logs_append_only", "audit_logs_no_truncate")
    expect(function_names).to eq(%w[protect_audit_logs_append_only rehome_company_audit_logs])
    expect(DatabaseIntegrity.verify!).to be(true)

    run_transactional(:down)
    expect(trigger_names).not_to include("audit_logs_append_only", "audit_logs_no_truncate")
    expect(function_names).to be_empty

    run_transactional(:up)
    expect(trigger_names).to include("audit_logs_append_only", "audit_logs_no_truncate")
    expect(function_names).to eq(%w[protect_audit_logs_append_only rehome_company_audit_logs])
    expect(DatabaseIntegrity.verify!).to be(true)
  ensure
    run_transactional(:up)
  end

  it "revokes UPDATE/DELETE/TRUNCATE from payroll_app on up, restores UPDATE/DELETE on down, and restricts rehome EXECUTE grants" do
    connection.transaction do
      unless connection.select_value("SELECT 1 FROM pg_roles WHERE rolname = 'payroll_app'").present?
        connection.execute("CREATE ROLE payroll_app NOLOGIN NOSUPERUSER NOBYPASSRLS")
      end
      bystander = "audit_g8_bystander_#{Process.pid}_#{SecureRandom.hex(4)}"
      connection.execute("CREATE ROLE #{connection.quote_column_name(bystander)} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      connection.execute("GRANT USAGE ON SCHEMA public TO payroll_app, #{connection.quote_column_name(bystander)}")
      connection.execute("GRANT SELECT, INSERT, UPDATE, DELETE, TRUNCATE ON TABLE audit_logs TO payroll_app")

      expect(table_privilege?("payroll_app", "UPDATE")).to be(true)
      expect(table_privilege?("payroll_app", "DELETE")).to be(true)
      expect(table_privilege?("payroll_app", "TRUNCATE")).to be(true)

      migration.up

      expect(table_privilege?("payroll_app", "SELECT")).to be(true)
      expect(table_privilege?("payroll_app", "INSERT")).to be(true)
      expect(table_privilege?("payroll_app", "UPDATE")).to be(false)
      expect(table_privilege?("payroll_app", "DELETE")).to be(false)
      expect(table_privilege?("payroll_app", "TRUNCATE")).to be(false)
      expect(table_privilege?("public", "UPDATE,DELETE,TRUNCATE")).to be(false)

      owner = connection.select_value("SELECT current_user")
      expect(function_privilege?(owner)).to be(true)
      expect(function_privilege?("payroll_app")).to be(true)
      expect(function_privilege?("public")).to be(false)
      expect(function_privilege?(bystander)).to be(false)
      expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

      migration.down

      expect(table_privilege?("payroll_app", "UPDATE")).to be(true)
      expect(table_privilege?("payroll_app", "DELETE")).to be(true)
      expect(table_privilege?("payroll_app", "TRUNCATE")).to be(false)
      expect(function_names).to be_empty

      raise ActiveRecord::Rollback
    end
  end
end
