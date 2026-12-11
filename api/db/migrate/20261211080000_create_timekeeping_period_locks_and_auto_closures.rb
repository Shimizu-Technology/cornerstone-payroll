# frozen_string_literal: true

require_relative "support/timekeeping_period_lock_guards"

# p2.09: timekeeping period locks (a reviewed date range closed to routine
# time changes, reopened only by an audited unlock) and the system record of
# an overdue open shift closed into review after 12 hours.
class CreateTimekeepingPeriodLocksAndAutoClosures < ActiveRecord::Migration[8.1]
  TABLES = TimekeepingPeriodLockGuards::TABLES

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_period_locks
    create_auto_closures
    execute TimekeepingPeriodLockGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Period lock and automatic close history must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_shift_auto_closures
    drop_table :timekeeping_period_locks
    execute "DROP FUNCTION IF EXISTS guard_timekeeping_shift_auto_closure_insert()"
    execute "DROP FUNCTION IF EXISTS prevent_timekeeping_shift_auto_closure_mutation()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_period_lock_lifecycle()"
  end

  private

  def create_period_locks
    create_table :timekeeping_period_locks do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.date :starts_on, null: false
      t.date :ends_on, null: false
      t.string :status, null: false, default: "locked"
      t.text :lock_reason, null: false
      t.references :locked_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :locked_at, null: false
      t.string :action_key, null: false
      t.string :request_fingerprint, null: false
      t.text :unlock_reason
      t.references :unlocked_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :unlocked_at
      t.string :unlock_action_key
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_period_locks_tenant_key
      t.index %i[company_id action_key], unique: true, name: :idx_tk_period_locks_scoped_key
      t.index %i[company_id unlock_action_key], unique: true, where: "unlock_action_key IS NOT NULL",
        name: :idx_tk_period_locks_scoped_unlock_key
      t.index %i[company_id status starts_on ends_on], name: :idx_tk_period_locks_company_range

      t.check_constraint "ends_on >= starts_on AND ends_on - starts_on <= 366", name: :tk_period_locks_range_check
      t.check_constraint "status IN ('locked', 'unlocked')", name: :tk_period_locks_status_check
      t.check_constraint "char_length(btrim(lock_reason)) BETWEEN 1 AND 1000", name: :tk_period_locks_reason_check
      t.check_constraint "char_length(btrim(action_key)) BETWEEN 1 AND 128", name: :tk_period_locks_action_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'", name: :tk_period_locks_fingerprint_check
      t.check_constraint <<~SQL.squish, name: :tk_period_locks_lifecycle_check
        (status = 'locked' AND unlock_reason IS NULL AND unlocked_by_user_id IS NULL AND unlocked_at IS NULL
          AND unlock_action_key IS NULL)
        OR (status = 'unlocked' AND unlocked_by_user_id IS NOT NULL AND unlocked_at IS NOT NULL
          AND unlock_reason IS NOT NULL AND char_length(btrim(unlock_reason)) BETWEEN 1 AND 1000
          AND unlock_action_key IS NOT NULL AND char_length(btrim(unlock_action_key)) BETWEEN 1 AND 128)
      SQL
      t.exclusion_constraint "company_id WITH =, daterange(starts_on, ends_on, '[]') WITH &&",
        using: :gist,
        where: "status = 'locked'",
        name: :tk_period_locks_no_overlap
    end
  end

  def create_auto_closures
    create_table :timekeeping_shift_auto_closures do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :shift_id, null: false
      t.bigint :closed_break_id
      t.string :prior_status, null: false
      t.integer :threshold_seconds, null: false
      t.datetime :original_clocked_in_at, null: false
      t.datetime :closed_at, null: false
      t.datetime :detected_at, null: false
      t.integer :worked_seconds, null: false
      t.boolean :required_details_missing, null: false, default: false
      t.boolean :period_locked, null: false, default: false
      t.text :reason, null: false
      t.jsonb :metadata, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_tk_shift_auto_closures_tenant_key
      t.index %i[company_id shift_id], unique: true, name: :idx_tk_shift_auto_closures_shift
      t.index %i[company_id detected_at], name: :idx_tk_shift_auto_closures_company_detected

      t.check_constraint "prior_status IN ('working', 'on_break')", name: :tk_shift_auto_closures_prior_status_check
      t.check_constraint "threshold_seconds BETWEEN 3600 AND 86400", name: :tk_shift_auto_closures_threshold_check
      t.check_constraint "closed_at >= original_clocked_in_at AND closed_at <= detected_at",
        name: :tk_shift_auto_closures_interval_check
      t.check_constraint "worked_seconds >= 0", name: :tk_shift_auto_closures_worked_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 1000", name: :tk_shift_auto_closures_reason_check
      t.check_constraint "jsonb_typeof(metadata) = 'object'", name: :tk_shift_auto_closures_metadata_check
      t.check_constraint "(prior_status = 'on_break') = (closed_break_id IS NOT NULL)",
        name: :tk_shift_auto_closures_break_check
    end

    add_foreign_key :timekeeping_shift_auto_closures, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_shift_auto_closures_subject, on_delete: :restrict
    add_foreign_key :timekeeping_shift_auto_closures, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_shift_auto_closures_shift, on_delete: :restrict
    add_foreign_key :timekeeping_shift_auto_closures, :timekeeping_breaks,
      column: %i[closed_break_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_shift_auto_closures_break, on_delete: :restrict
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
