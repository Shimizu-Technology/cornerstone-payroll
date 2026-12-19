# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206200000_harden_audit_log_rehome_function")

RSpec.describe HardenAuditLogRehomeFunction, :ddl do
  self.use_transactional_tests = false

  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:connection) { ApplicationRecord.connection }

  def run_transactional(direction)
    ApplicationRecord.transaction { migration.public_send(direction) }
  end

  def rehome_function_source
    connection.select_value(<<~SQL)
      SELECT p.prosrc FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = current_schema()
        AND p.oid = to_regprocedure('#{RlsDatabase::REHOME_AUDIT_LOGS}')
    SQL
  end

  def function_privilege?(role)
    connection.select_value(
      "SELECT has_function_privilege(#{connection.quote(role)}, to_regprocedure('#{RlsDatabase::REHOME_AUDIT_LOGS}'), 'EXECUTE')"
    )
  end

  it "rolls down to #939's version and restores the hardened function and DatabaseIntegrity on up" do
    source = rehome_function_source
    expect(source).to include("audit_logs#rehomed", "organization_id = p_source_organization_id")
    expect(source).not_to include("pg_current_xact_id")
    expect(DatabaseIntegrity.verify!).to be(true)
    expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

    run_transactional(:down)
    down_source = rehome_function_source
    expect(down_source).to include("pg_current_xact_id")
    expect(down_source).not_to include("audit_logs#rehomed")
    expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)
    expect { DatabaseIntegrity.verify! }.to raise_error(/integrity functions differ:.*rehome_company_audit_logs/)

    run_transactional(:up)
    up_source = rehome_function_source
    expect(up_source).to include("audit_logs#rehomed", "organization_id = p_source_organization_id")
    expect(up_source).not_to include("pg_current_xact_id")
    expect(DatabaseIntegrity.verify!).to be(true)
    expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)
  ensure
    run_transactional(:up)
  end

  it "restricts EXECUTE grants to owner and payroll_app across both up and down" do
    connection.transaction do
      unless connection.select_value("SELECT 1 FROM pg_roles WHERE rolname = 'payroll_app'").present?
        connection.execute("CREATE ROLE payroll_app NOLOGIN NOSUPERUSER NOBYPASSRLS")
      end
      bystander = "audit_943_bystander_#{Process.pid}_#{SecureRandom.hex(4)}"
      connection.execute("CREATE ROLE #{connection.quote_column_name(bystander)} NOLOGIN NOSUPERUSER NOBYPASSRLS")
      connection.execute("GRANT USAGE ON SCHEMA public TO payroll_app, #{connection.quote_column_name(bystander)}")
      owner = connection.select_value("SELECT current_user")

      TenantScope.as_system(reason: "Verify rehome EXECUTE grants across migration down/up") do
        migration.down
        expect(function_privilege?(owner)).to be(true)
        expect(function_privilege?("payroll_app")).to be(true)
        expect(function_privilege?("public")).to be(false)
        expect(function_privilege?(bystander)).to be(false)
        expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

        migration.up
        expect(function_privilege?(owner)).to be(true)
        expect(function_privilege?("payroll_app")).to be(true)
        expect(function_privilege?("public")).to be(false)
        expect(function_privilege?(bystander)).to be(false)
        expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)
      end

      raise ActiveRecord::Rollback
    end
  end
end
