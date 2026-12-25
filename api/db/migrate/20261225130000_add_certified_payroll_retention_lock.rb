# frozen_string_literal: true

require_relative "support/certified_payroll_guards"
require_relative "support/certified_payroll_report_guards"
require_relative "support/certified_payroll_signature_guards"
require_relative "support/certified_payroll_retention_guards"

# Certified payroll CP-1.8a (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §6
# item 4): the dated retention lock on the tables certified payroll owns.
#
# Adds retention_locked_until to certified_payroll_projects and
# certified_payroll_reports, computed by triggers (max(pay date + 6 years,
# prime contract completion + 3 years); NULL, an indefinite hold, while the
# completion date is blank), and backfills both. Installs the retention lock:
# no DELETE of a held row and no TRUNCATE on reports, signatures, projects,
# wage determinations (the WD PDF rows) and time entries. Reports, signatures,
# projects and WDs were refused every delete before; their guards now leave a
# DELETE to the retention lock, so a row can go only once its date has passed.
#
# A pay period's pay date correction or commit recomputes the dates of the
# reports built from it and the projects with hours on it (a trigger on
# pay_periods; nothing on payroll_items), found through a GIN index on the
# reports' source pay periods (the reports table is still dark and small).
#
# Adds certified_payroll_storage_key_held(text) for
# CertifiedPayroll::RetentionHold (granted to payroll_app here when the role
# exists, and by db/rls_runtime_role.sql on a fresh bootstrap).
#
# No new table (RLS_PROTECTED_TABLES unchanged). down refuses while any row
# the lock protects exists (29 CFR 5.5(a)(3)(i)), like CP-1.7.
class AddCertifiedPayrollRetentionLock < ActiveRecord::Migration[8.1]
  PROJECTS = :certified_payroll_projects
  REPORTS = :certified_payroll_reports
  # The pay period refresh finds the reports built from a pay period through it.
  SOURCE_INDEX = "idx_certified_reports_source_pay_periods"
  # pay_periods first: down drops the pay date refresh trigger on it.
  ROLLBACK_LOCK_ORDER = %i[
    pay_periods certified_payroll_projects certified_payroll_reports certified_payroll_signatures
    certified_payroll_wage_determinations certified_payroll_time_entries
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column PROJECTS, :retention_locked_until, :date
    add_column REPORTS, :retention_locked_until, :date
    add_index REPORTS, :source_pay_period_ids, using: :gin, name: SOURCE_INDEX

    schema = connection.select_value("SELECT current_schema()")
    execute CertifiedPayrollGuards.project_schema_sql(retention_lock: true)
    execute CertifiedPayrollGuards.wd_schema_sql(schema, retention_lock: true)
    execute CertifiedPayrollSignatureGuards.schema_sql(schema, retention_lock: true)
    execute CertifiedPayrollReportGuards.schema_sql(schema, require_signature: true, retention_lock: true)
    execute CertifiedPayrollRetentionGuards.schema_sql(schema)

    # Every row, whatever the session's tenant: the triggers write the dates.
    execute "SET LOCAL row_security = off"
    execute "UPDATE #{REPORTS} SET retention_locked_until = NULL"
    execute "UPDATE #{PROJECTS} SET retention_locked_until = NULL"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN SHARE MODE NOWAIT"
    if protected_rows?
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll records under the retention lock must be kept (29 CFR 5.5(a)(3)(i)), so this lock stays: " \
        "roll forward. Application code can go back past CP-1.8a without this rollback: older builds never read " \
        "retention_locked_until and don't delete these records, and cleanup jobs on an older build still skip " \
        "signature and wage determination files."
    end

    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    schema = connection.select_value("SELECT current_schema()")
    execute CertifiedPayrollRetentionGuards.drop_sql
    execute CertifiedPayrollReportGuards.schema_sql(schema, require_signature: true)
    execute CertifiedPayrollSignatureGuards.schema_sql(schema)
    execute CertifiedPayrollGuards.wd_schema_sql(schema)
    execute CertifiedPayrollGuards.project_schema_sql
    remove_index REPORTS, name: SOURCE_INDEX
    remove_column REPORTS, :retention_locked_until
    remove_column PROJECTS, :retention_locked_until
  end

  private

  # Anything the retention lock refuses to delete today: a report, signature or
  # wage determination, or hours on a committed payroll.
  def protected_rows?
    connection.select_value(<<~SQL)
      SELECT EXISTS (SELECT 1 FROM certified_payroll_reports)
        OR EXISTS (SELECT 1 FROM certified_payroll_signatures)
        OR EXISTS (SELECT 1 FROM certified_payroll_wage_determinations)
        OR EXISTS (
          SELECT 1 FROM certified_payroll_time_entries e JOIN pay_periods pp ON pp.id = e.pay_period_id
          WHERE pp.committed_at IS NOT NULL OR pp.status = 'committed'
        )
    SQL
  end
end
