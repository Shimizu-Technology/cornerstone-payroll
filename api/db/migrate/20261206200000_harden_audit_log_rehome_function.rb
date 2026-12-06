# frozen_string_literal: true

require_relative "support/audit_log_append_only_guards"

# Follow-up to #939 (WISP addendum G-8, issue #943):
# Hardens `rehome_company_audit_logs(bigint, bigint, bigint)` so it performs the
# `UPDATE companies SET organization_id = dest WHERE id = p_company AND
# organization_id = p_source` move itself (dropping the prior xmin check that a
# no-op company write could pass) and appends an immutable `audit_logs#rehomed`
# trace row.
#
# Lock profile: function replacement only (pg_proc catalog update + function ACL
# grants). Acquires no locks on `companies` or `audit_logs`, bounded by
# SET LOCAL lock_timeout = '5s'.
class HardenAuditLogRehomeFunction < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute AuditLogAppendOnlyGuards.rehome_function_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute AuditLogAppendOnlyGuards.legacy_v1_rehome_function_sql(current_schema)
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end
end
