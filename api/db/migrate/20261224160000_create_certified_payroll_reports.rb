# frozen_string_literal: true

require_relative "support/certified_payroll_report_guards"

# Certified payroll CP-1.5 (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §4.4
# item 12): weekly certified payroll reports. One row is one revision of one
# report: a project's workweek, numbered with the project's payroll sequence
# number (29 CFR 5.5(a)(3)(ii)(A): weekly, numbered payrolls). A No Work
# report has no pay period. The calculation snapshot holds the report's rows
# and All Work figures, built from committed frozen certified lines.
#
# Exactly one revision of a report number is live (not superseded), one live
# report covers a project's week, and a project has at most one live Final
# report. A late report (late_after_report_id) names the later week's report
# it was submitted after. CertifiedPayrollReportGuards keeps identity fixed, lets figures
# change only on drafts, limits status moves and refuses every delete.
#
# Additive: one new table under the standard company RLS policy
# (EXPECT_RLS 332 -> 333). Nothing writes to it unless the demo-only
# payroll.certified_payroll switch is open.
class CreateCertifiedPayrollReports < ActiveRecord::Migration[8.1]
  TABLE = :certified_payroll_reports
  STATUSES = CertifiedPayrollReportGuards::STATUSES
  ROLLBACK_LOCK_ORDER = %i[companies users pay_periods certified_payroll_projects certified_payroll_reports].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :project_id, null: false
      # The run that paid the week (the first by pay date when several did); NULL only on a No Work report.
      t.bigint :pay_period_id
      t.bigint :source_pay_period_ids, array: true, null: false, default: []
      t.integer :payroll_sequence_number, null: false
      t.integer :revision_number, null: false, default: 0
      t.string :revision_reason, limit: 500
      t.bigint :supersedes_report_id
      # A late report: a week that became reportable after a report for a later week already existed. It takes the
      # next number and names that report (the WH-347 notes say "submitted after report #N"); NULL otherwise.
      t.bigint :late_after_report_id
      t.date :week_starting_on, null: false
      t.date :week_ending_on, null: false
      t.boolean :no_work_performed, null: false, default: false
      t.boolean :final_report, null: false, default: false
      t.string :status, null: false, default: "draft", limit: 30
      # Every wage determination and modification the week's lines used (SPEC §6 item 1).
      t.jsonb :wd_references_snapshot, null: false, default: []
      t.jsonb :calculation_snapshot, null: false, default: {}
      t.string :snapshot_sha256, null: false, limit: 64
      t.datetime :built_at, null: false
      t.bigint :built_by_user_id, null: false
      t.datetime :ready_at
      t.bigint :ready_by_user_id
      t.bigint :created_by_user_id, null: false
      t.timestamps null: false

      t.index %i[id company_id], unique: true, name: "idx_certified_reports_tenant_key"
      t.index %i[project_id payroll_sequence_number revision_number], unique: true, name: "idx_certified_reports_number_revision"
      t.index %i[project_id payroll_sequence_number], unique: true, where: "status <> 'superseded'", name: "idx_certified_reports_live_number"
      t.index %i[project_id week_starting_on], unique: true, where: "status <> 'superseded'", name: "idx_certified_reports_live_week"
      t.index :project_id, unique: true, where: "final_report AND status <> 'superseded'", name: "idx_certified_reports_live_final"
      t.index :supersedes_report_id, unique: true, where: "supersedes_report_id IS NOT NULL", name: "idx_certified_reports_supersedes"
      t.index %i[late_after_report_id company_id], where: "late_after_report_id IS NOT NULL", name: "idx_certified_reports_late_after"
      t.index %i[company_id project_id week_starting_on], name: "idx_certified_reports_company_week"
      t.index %i[project_id company_id], name: "idx_certified_reports_project"
      t.index %i[pay_period_id company_id], where: "pay_period_id IS NOT NULL", name: "idx_certified_reports_pay_period"
      t.index :built_by_user_id, name: "idx_certified_reports_built_by"
      t.index :ready_by_user_id, where: "ready_by_user_id IS NOT NULL", name: "idx_certified_reports_ready_by"
      t.index :created_by_user_id, name: "idx_certified_reports_created_by"

      t.check_constraint "status IN (#{STATUSES.map { |status| "'#{status}'" }.join(', ')})", name: "certified_reports_status_check"
      t.check_constraint "payroll_sequence_number >= 1 AND revision_number >= 0", name: "certified_reports_number_check"
      t.check_constraint <<~SQL.squish, name: "certified_reports_revision_check"
        (revision_number = 0 AND supersedes_report_id IS NULL AND revision_reason IS NULL)
        OR (revision_number > 0 AND supersedes_report_id IS NOT NULL AND btrim(coalesce(revision_reason, '')) <> '')
      SQL
      t.check_constraint "week_ending_on = week_starting_on + 6", name: "certified_reports_week_check"
      # A late report covers an earlier week than the report it follows, so it is never the project's last (Final) week.
      t.check_constraint "NOT (final_report AND late_after_report_id IS NOT NULL)", name: "certified_reports_late_final_check"
      t.check_constraint <<~SQL.squish, name: "certified_reports_pay_period_check"
        (no_work_performed AND pay_period_id IS NULL AND cardinality(source_pay_period_ids) = 0)
        OR (NOT no_work_performed AND pay_period_id IS NOT NULL AND pay_period_id = ANY (source_pay_period_ids)
          AND array_position(source_pay_period_ids, NULL) IS NULL)
      SQL
      t.check_constraint "snapshot_sha256 ~ '^[0-9a-f]{64}$'", name: "certified_reports_sha_check"
      t.check_constraint "jsonb_typeof(calculation_snapshot) = 'object' AND jsonb_typeof(wd_references_snapshot) = 'array'",
        name: "certified_reports_json_check"
      # A draft has never been marked ready (reopen clears both); every later status passed through ready_for_signature.
      t.check_constraint <<~SQL.squish, name: "certified_reports_ready_pair_check"
        (status = 'draft' AND ready_at IS NULL AND ready_by_user_id IS NULL)
        OR (status <> 'draft' AND ready_at IS NOT NULL AND ready_by_user_id IS NOT NULL)
      SQL
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :certified_payroll_projects, column: %i[project_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_reports_project", on_delete: :restrict
    add_foreign_key TABLE, :pay_periods, column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_reports_pay_period", on_delete: :restrict
    add_foreign_key TABLE, TABLE, column: %i[supersedes_report_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_reports_supersedes", on_delete: :restrict
    add_foreign_key TABLE, TABLE, column: %i[late_after_report_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_reports_late_after", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :built_by_user_id, name: "fk_certified_reports_built_by", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :ready_by_user_id, name: "fk_certified_reports_ready_by", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :created_by_user_id, name: "fk_certified_reports_created_by", on_delete: :restrict

    execute CertifiedPayrollReportGuards.schema_sql(connection.select_value("SELECT current_schema()"))
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLE} IN SHARE MODE NOWAIT"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll reports must be retained (29 CFR 5.5(a)(3)(i)). Roll back the application code instead."
    end

    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    execute CertifiedPayrollReportGuards.drop_sql
    drop_table TABLE
  end

  private

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
