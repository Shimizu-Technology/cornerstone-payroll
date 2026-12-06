# frozen_string_literal: true

require_relative "support/audit_log_append_only_guards"

# WISP Platform Security Addendum G-8:
# Enforces database-level append-only protection on `audit_logs`:
# - Revokes UPDATE, DELETE, TRUNCATE on `audit_logs` from `payroll_app` (and
#   revokes all table privileges from PUBLIC).
# - Installs BEFORE UPDATE OR DELETE and BEFORE TRUNCATE triggers that reject
#   mutations unless an explicit owner-only escape hatch is set or the narrowly
#   scoped SECURITY DEFINER rehome_company_audit_logs(...) function runs during
#   an organization transfer.
# - No table rewrite; trigger DDL uses CREATE OR REPLACE TRIGGER (acquiring
#   SHARE ROW EXCLUSIVE on `audit_logs` rather than ACCESS EXCLUSIVE on
#   re-install), bounded by SET LOCAL lock_timeout = '5s'.
class EnforceAuditLogsAppendOnly < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute AuditLogAppendOnlyGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute AuditLogAppendOnlyGuards.drop_sql(current_schema)
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end
end
