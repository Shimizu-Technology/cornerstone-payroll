# frozen_string_literal: true

require_relative "support/certified_payroll_retention_guards"

# Certified payroll CP-1.8a, PR B (docs/certified-payroll/BUILD_PLAN.md): the
# retention lock on shared payroll tables.
#
# - payroll_item_certified_lines (the frozen certified calculation lines) join
#   the retention lock: no DELETE of a line on a committed payroll before its
#   retention date, no TRUNCATE. Non-certified paychecks have no rows here, so
#   their deletes never reach this trigger.
# - employees: an employee who appears on held certified payroll (a held
#   report, or a held frozen line on a committed payroll) can't be deleted,
#   and their name, SSN, address, phone and email can't be cleared. The
#   UPDATE trigger fires only for those columns and returns without a query
#   unless one goes from a value to blank; a DELETE is index lookups.
#
# up installs only the lock function (now with the line branch), the line
# triggers and the employee guard: it locks payroll_item_certified_lines and
# employees, nothing else. No new table (RLS_PROTECTED_TABLES unchanged).
# down refuses while a held report or a frozen line on a committed payroll
# exists (29 CFR 5.5(a)(3)(i)).
class AddCertifiedPayrollRetentionSharedGuards < ActiveRecord::Migration[8.1]
  # pay_periods: down reads which payrolls are committed and must not race a commit.
  ROLLBACK_LOCK_ORDER = %i[employees payroll_item_certified_lines pay_periods certified_payroll_reports].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    schema = connection.select_value("SELECT current_schema()")
    execute CertifiedPayrollRetentionGuards.line_schema_sql(schema)
    execute CertifiedPayrollRetentionGuards.employee_schema_sql(schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN SHARE MODE NOWAIT"
    if protected_rows?
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll reports or frozen certified lines under the retention lock exist, so the guards on the lines and " \
        "employees must stay (29 CFR 5.5(a)(3)(i)): roll forward. Application code can go back past this change without " \
        "this rollback; older builds don't delete these rows, but their bulk clear of a shared email fails as a whole when it matches a kept employee."
    end

    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    execute CertifiedPayrollRetentionGuards.drop_employee_sql
    execute CertifiedPayrollRetentionGuards.drop_line_sql
    execute CertifiedPayrollRetentionGuards.enforce_without_lines_sql(connection.select_value("SELECT current_schema()"))
  end

  private

  def protected_rows?
    connection.select_value(<<~SQL)
      SELECT EXISTS (SELECT 1 FROM certified_payroll_reports WHERE #{CertifiedPayrollRetentionGuards.held('retention_locked_until')})
        OR EXISTS (
          SELECT 1 FROM payroll_item_certified_lines l JOIN pay_periods pp ON pp.id = l.pay_period_id AND pp.company_id = l.company_id
          WHERE pp.committed_at IS NOT NULL OR pp.status = 'committed'
        )
    SQL
  end
end
