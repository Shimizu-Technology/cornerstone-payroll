# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206130000_enforce_audit_logs_append_only")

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
end
