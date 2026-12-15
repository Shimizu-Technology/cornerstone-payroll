# frozen_string_literal: true

require_relative "support/certified_payroll_guards"

# Certified payroll CP-1.1 (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §4.2
# item 6): the hours input. One row is one line of work on one local work date:
# which employee, on which project (none for private or shop work) and as which
# classification, for how many hours, in which order that day. Overtime is
# derived later (CP-1.3b), never entered. Nothing calculates from these rows
# yet, and the payroll.certified_payroll switch that unlocks the screen is
# demo-only and off by default.
#
# The table carries company_id, composite tenant keys to its pay period,
# employee, project and classification, and the company RLS policy. A trigger
# (CertifiedPayrollGuards) refuses any change while the pay period's current
# status is past calculated (approved, committed) or the period is voided, so
# unapprove reopens the entries before commit. sequence_in_day is unique per
# pay period, employee and work date, so a void-and-replace correction run can
# carry its own entries for the same days.
class CreateCertifiedPayrollTimeEntries < ActiveRecord::Migration[8.1]
  TABLE = :certified_payroll_time_entries
  TABLES = [ TABLE ].freeze
  SOURCE_TYPES = %w[native_timekeeping foreman_sheet manual_entry csv_import external_time_tracking].freeze
  MAX_SEQUENCE = 99
  # Foreign key parents before their children, for the rollback lock.
  ROLLBACK_LOCK_ORDER = %i[
    companies users employees pay_periods certified_payroll_projects certified_payroll_classifications certified_payroll_time_entries
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.bigint :employee_id, null: false
      # The local date in the company's workweek timezone, and the first day of its workweek.
      t.date :work_date, null: false
      t.date :workweek_started_on, null: false
      t.datetime :started_at
      t.integer :sequence_in_day, null: false
      # NULL is private, shop or other non-covered work, so All Work ties out.
      t.bigint :project_id
      t.bigint :classification_id
      t.decimal :hours_worked, null: false, precision: 8, scale: 4
      t.string :source_type, null: false, limit: 30
      t.jsonb :source_reference_ids, null: false, default: []
      t.bigint :entered_by_user_id, null: false
      t.timestamps null: false

      t.index %i[pay_period_id employee_id work_date sequence_in_day], unique: true, name: "idx_certified_payroll_time_entries_sequence"
      t.index %i[id company_id], unique: true, name: "idx_certified_payroll_time_entries_tenant_key"
      t.index %i[company_id employee_id work_date], name: "idx_certified_payroll_time_entries_employee_date"
      t.index %i[pay_period_id company_id], name: "idx_certified_payroll_time_entries_pay_period"
      t.index %i[employee_id company_id], name: "idx_certified_payroll_time_entries_employee"
      t.index %i[project_id company_id], where: "project_id IS NOT NULL", name: "idx_certified_payroll_time_entries_project"
      t.index %i[classification_id company_id], where: "classification_id IS NOT NULL", name: "idx_certified_payroll_time_entries_classification"
      t.index :entered_by_user_id, name: "idx_certified_payroll_time_entries_entered_by"

      t.check_constraint "sequence_in_day BETWEEN 1 AND #{MAX_SEQUENCE}", name: "certified_payroll_time_entries_sequence_check"
      t.check_constraint "hours_worked > 0 AND hours_worked <= 24", name: "certified_payroll_time_entries_hours_check"
      # A covered line names its classification; the rate comes from it.
      t.check_constraint "project_id IS NULL OR classification_id IS NOT NULL", name: "certified_payroll_time_entries_classification_check"
      t.check_constraint "source_type IN (#{SOURCE_TYPES.map { |value| connection.quote(value) }.join(', ')})",
        name: "certified_payroll_time_entries_source_type_check"
      t.check_constraint "jsonb_typeof(source_reference_ids) = 'array'", name: "certified_payroll_time_entries_source_refs_check"
      t.check_constraint "workweek_started_on <= work_date AND work_date - workweek_started_on < 7",
        name: "certified_payroll_time_entries_workweek_check"
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :pay_periods, column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_time_entries_pay_period", on_delete: :restrict
    add_foreign_key TABLE, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_time_entries_employee", on_delete: :restrict
    add_foreign_key TABLE, :certified_payroll_projects, column: %i[project_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_time_entries_project", on_delete: :restrict
    add_foreign_key TABLE, :certified_payroll_classifications, column: %i[classification_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_time_entries_classification", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :entered_by_user_id, name: "fk_certified_payroll_time_entries_entered_by", on_delete: :restrict

    execute CertifiedPayrollGuards.time_entry_schema_sql(connection.select_value("SELECT current_schema()"))
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll hours must be retained. Stop using the hours screen and roll back the application code."
    end

    drop_table TABLE
    execute CertifiedPayrollGuards.drop_time_entry_sql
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
