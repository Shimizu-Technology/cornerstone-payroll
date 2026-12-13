# frozen_string_literal: true

# Native-time switch dates for profitability across the time change (p2.07).
#
# timekeeping_time_authority_boundaries records, for the practice company,
# the date from which Payroll's own time (work lines, Log my day, time-only
# entries) is the authority instead of Tax's Work Hours feed: one company-wide
# date, and per-person dates for a Tax user or a time-only contributor. Before
# a person's date, Tax is the authority; on and after it, Payroll is. A legacy
# refresh reads these under the organization lock and never writes Tax rows
# into a native interval. Retiring a date keeps it, with who and why.
#
# work_hour_imports.reconciliation keeps what each refresh replaced, kept and
# held back, so repeated refreshes stay traceable.
require_relative "support/timekeeping_time_authority_guards"

class CreateTimekeepingTimeAuthorityBoundaries < ActiveRecord::Migration[8.1]
  TABLES = %w[timekeeping_time_authority_boundaries].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_boundaries
    add_column :work_hour_imports, :reconciliation, :jsonb, null: false, default: {}
    execute TimekeepingTimeAuthorityGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE timekeeping_time_authority_boundaries IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_time_authority_boundaries)")
      raise ActiveRecord::IrreversibleMigration,
        "Native time switch dates must be retained. Roll back the application code and keep this table."
    end

    remove_column :work_hour_imports, :reconciliation
    drop_table :timekeeping_time_authority_boundaries
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_time_authority_boundary()"
  end

  private

  def create_boundaries
    create_table :timekeeping_time_authority_boundaries do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      # company: everyone without a date of their own; tax_user: one Tax
      # user (and the employee their staff link names); time_only_user: one
      # time-only contributor's login.
      t.string :subject_kind, null: false
      t.bigint :tax_user_id
      t.references :user, foreign_key: { on_delete: :restrict }
      t.date :effective_on, null: false
      t.string :status, null: false, default: "active"
      t.text :reason, null: false
      t.references :set_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :retired_by_user, index: { name: :idx_tk_time_authority_retired_by }, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :retired_at
      t.text :retire_reason
      t.timestamps

      t.index %i[company_id status], name: :idx_tk_time_authority_company_status
      t.index "company_id, subject_kind, COALESCE(tax_user_id, 0), COALESCE(user_id, 0)",
        unique: true, where: "status = 'active'", name: :idx_tk_time_authority_one_active
      t.check_constraint <<~SQL.squish, name: :tk_time_authority_subject_check
        (subject_kind = 'company' AND tax_user_id IS NULL AND user_id IS NULL)
        OR (subject_kind = 'tax_user' AND tax_user_id > 0 AND user_id IS NULL)
        OR (subject_kind = 'time_only_user' AND tax_user_id IS NULL AND user_id IS NOT NULL)
      SQL
      t.check_constraint <<~SQL.squish, name: :tk_time_authority_lifecycle_check
        (status = 'active' AND retired_at IS NULL AND retired_by_user_id IS NULL AND retire_reason IS NULL)
        OR (status = 'retired' AND retired_at IS NOT NULL AND retired_by_user_id IS NOT NULL
            AND char_length(btrim(retire_reason)) BETWEEN 1 AND 500)
      SQL
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 500", name: :tk_time_authority_reason_check
    end
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
