# frozen_string_literal: true

require_relative "support/certified_payroll_retention_guards"

# Certified payroll CP-1.8a, PR B (docs/certified-payroll/BUILD_PLAN.md): the
# retention lock on shared payroll tables.
#
# - payroll_item_certified_lines (the frozen certified calculation lines) join
#   the retention lock: no DELETE of a line on a committed payroll before its
#   retention date, no TRUNCATE. Non-certified paychecks have no rows here, so
#   their deletes never reach this trigger.
# - employees: an employee who appears on a held certified report can't be
#   deleted, and their name, SSN, address, phone and email can't be cleared.
#   The UPDATE trigger fires only for those columns and returns without a
#   query unless one goes from a value to blank; a DELETE is one index lookup.
#
# No new table (RLS_PROTECTED_TABLES unchanged). down refuses while a held
# report exists (29 CFR 5.5(a)(3)(i)).
class AddCertifiedPayrollRetentionSharedGuards < ActiveRecord::Migration[8.1]
  ROLLBACK_LOCK_ORDER = %i[employees payroll_item_certified_lines certified_payroll_reports].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    schema = connection.select_value("SELECT current_schema()")
    execute CertifiedPayrollRetentionGuards.schema_sql(schema, include_lines: true)
    execute CertifiedPayrollRetentionGuards.employee_schema_sql(schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN SHARE MODE NOWAIT"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM certified_payroll_reports WHERE retention_locked_until IS NULL OR retention_locked_until >= CURRENT_DATE)")
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll reports under the retention lock exist, so the guards on their frozen lines and employees must " \
        "stay (29 CFR 5.5(a)(3)(i)): roll forward. Application code can go back past this change without this rollback; " \
        "older builds don't delete these rows."
    end

    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    execute CertifiedPayrollRetentionGuards.drop_employee_sql
    execute CertifiedPayrollRetentionGuards.drop_line_sql
    execute CertifiedPayrollRetentionGuards.schema_sql(connection.select_value("SELECT current_schema()"))
  end
end
