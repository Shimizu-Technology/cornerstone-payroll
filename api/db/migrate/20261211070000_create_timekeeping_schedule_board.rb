# frozen_string_literal: true

require_relative "support/timekeeping_schedule_board_guards"

# p2.08: weekly schedule board, presets, dated scheduled shifts, clock-in
# attendance evidence and the per-assignment Flexible hours exemption.
class CreateTimekeepingScheduleBoard < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_schedule_presets
    timekeeping_scheduled_shifts
    timekeeping_shift_attendances
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :timekeeping_worker_assignments, :flexible_hours, :boolean, null: false, default: false
    create_presets
    create_scheduled_shifts
    create_shift_attendances
    execute TimekeepingScheduleBoardGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')}, timekeeping_worker_assignments IN ACCESS EXCLUSIVE MODE"
    retained = TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") } ||
      connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_worker_assignments WHERE flexible_hours)")
    if retained
      raise ActiveRecord::IrreversibleMigration, "Schedule, attendance and Flexible hours history must be retained. Switch off Phone clock and roll back the application code."
    end

    execute "DROP TRIGGER IF EXISTS timekeeping_worker_assignments_flexible_hours ON timekeeping_worker_assignments"
    drop_table :timekeeping_shift_attendances
    drop_table :timekeeping_scheduled_shifts
    drop_table :timekeeping_schedule_presets
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_assignment_flexible_hours()"
    execute "DROP FUNCTION IF EXISTS guard_timekeeping_shift_attendance_insert()"
    execute "DROP FUNCTION IF EXISTS prevent_timekeeping_shift_attendance_mutation()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_scheduled_shift_lifecycle()"
    remove_column :timekeeping_worker_assignments, :flexible_hours
  end

  private

  def create_presets
    create_table :timekeeping_schedule_presets do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :name, null: false
      t.integer :start_time_minutes, null: false
      t.integer :end_time_minutes, null: false
      t.boolean :crosses_midnight, null: false, default: false
      t.integer :early_clock_in_minutes, null: false, default: 5
      t.string :status, null: false, default: "active"
      t.datetime :archived_at
      t.references :archived_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :created_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_schedule_presets_tenant_key
      t.index %i[company_id status], name: :idx_tk_schedule_presets_company_status
      t.index "company_id, lower(btrim(name))",
        unique: true,
        where: "status = 'active'",
        name: :idx_tk_schedule_presets_active_name

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 120", name: :tk_schedule_presets_name_check
      t.check_constraint "start_time_minutes BETWEEN 0 AND 1439", name: :tk_schedule_presets_start_minutes_check
      t.check_constraint "end_time_minutes BETWEEN 0 AND 1439", name: :tk_schedule_presets_end_minutes_check
      t.check_constraint <<~SQL.squish, name: :tk_schedule_presets_window_check
        (crosses_midnight = FALSE AND end_time_minutes > start_time_minutes)
        OR (crosses_midnight = TRUE AND end_time_minutes < start_time_minutes)
      SQL
      t.check_constraint "early_clock_in_minutes BETWEEN 0 AND 120", name: :tk_schedule_presets_early_window_check
      t.check_constraint "status IN ('active', 'archived')", name: :tk_schedule_presets_status_check
      t.check_constraint <<~SQL.squish, name: :tk_schedule_presets_archival_check
        (status = 'active' AND archived_at IS NULL AND archived_by_user_id IS NULL)
        OR (status = 'archived' AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL)
      SQL
    end
  end

  def create_scheduled_shifts
    create_table :timekeeping_scheduled_shifts do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :preset_id
      t.date :work_date, null: false
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.datetime :starts_at, null: false
      t.datetime :ends_at, null: false
      t.integer :early_clock_in_minutes, null: false, default: 5
      t.string :status, null: false, default: "scheduled"
      t.datetime :cleared_at
      t.references :cleared_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.text :clear_reason
      t.references :created_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_scheduled_shifts_tenant_key
      t.index %i[id company_id clock_subject_id], unique: true, name: :idx_tk_scheduled_shifts_subject_key
      t.index %i[company_id work_date status], name: :idx_tk_scheduled_shifts_company_date
      t.index %i[company_id clock_subject_id starts_at], name: :idx_tk_scheduled_shifts_subject_start
      t.index :preset_id, where: "preset_id IS NOT NULL", name: :idx_tk_scheduled_shifts_preset

      t.check_constraint "ends_at > starts_at AND ends_at <= starts_at + interval '24 hours'",
        name: :tk_scheduled_shifts_window_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64", name: :tk_scheduled_shifts_timezone_check
      t.check_constraint "early_clock_in_minutes BETWEEN 0 AND 120", name: :tk_scheduled_shifts_early_window_check
      t.check_constraint "status IN ('scheduled', 'cleared')", name: :tk_scheduled_shifts_status_check
      t.check_constraint <<~SQL.squish, name: :tk_scheduled_shifts_lifecycle_check
        (status = 'scheduled' AND cleared_at IS NULL AND cleared_by_user_id IS NULL AND clear_reason IS NULL)
        OR (status = 'cleared' AND cleared_at IS NOT NULL AND cleared_by_user_id IS NOT NULL
            AND clear_reason IS NOT NULL AND char_length(btrim(clear_reason)) BETWEEN 1 AND 500)
      SQL
      t.exclusion_constraint "company_id WITH =, clock_subject_id WITH =, tsrange(starts_at, ends_at, '[)') WITH &&",
        using: :gist,
        where: "status = 'scheduled'",
        name: :tk_scheduled_shifts_no_overlap
    end

    add_foreign_key :timekeeping_scheduled_shifts, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_scheduled_shifts_subject, on_delete: :restrict
    add_foreign_key :timekeeping_scheduled_shifts, :timekeeping_schedule_presets,
      column: %i[preset_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_scheduled_shifts_preset, on_delete: :restrict
  end

  def create_shift_attendances
    create_table :timekeeping_shift_attendances do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :shift_id, null: false
      t.bigint :scheduled_shift_id
      t.string :attendance_status, null: false
      t.string :capture_channel, null: false
      t.boolean :flexible_hours, null: false, default: false
      t.boolean :unscheduled_review_required, null: false, default: false
      t.datetime :clocked_in_at, null: false
      t.datetime :scheduled_starts_at
      t.datetime :scheduled_ends_at
      t.integer :early_clock_in_minutes
      t.integer :minutes_from_scheduled_start
      t.datetime :created_at, null: false

      t.index %i[company_id shift_id], unique: true, name: :idx_tk_shift_attendances_shift
      t.index %i[company_id scheduled_shift_id],
        where: "scheduled_shift_id IS NOT NULL",
        name: :idx_tk_shift_attendances_scheduled_shift
      t.index %i[company_id clock_subject_id clocked_in_at], name: :idx_tk_shift_attendances_subject_history

      t.check_constraint "attendance_status IN ('early', 'on_time', 'late', 'unscheduled')",
        name: :tk_shift_attendances_status_check
      t.check_constraint "capture_channel IN ('phone', 'staff_assisted', 'worker_recovery')", name: :tk_shift_attendances_channel_check
      t.check_constraint <<~SQL.squish, name: :tk_shift_attendances_schedule_check
        (attendance_status = 'unscheduled' AND scheduled_shift_id IS NULL AND scheduled_starts_at IS NULL
          AND scheduled_ends_at IS NULL AND early_clock_in_minutes IS NULL AND minutes_from_scheduled_start IS NULL)
        OR (attendance_status <> 'unscheduled' AND scheduled_shift_id IS NOT NULL AND scheduled_starts_at IS NOT NULL
          AND scheduled_ends_at IS NOT NULL AND early_clock_in_minutes IS NOT NULL AND minutes_from_scheduled_start IS NOT NULL)
      SQL
      t.check_constraint "unscheduled_review_required = (attendance_status = 'unscheduled' AND NOT flexible_hours)",
        name: :tk_shift_attendances_review_check
    end

    add_foreign_key :timekeeping_shift_attendances, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_shift_attendances_subject, on_delete: :restrict
    add_foreign_key :timekeeping_shift_attendances, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_shift_attendances_shift, on_delete: :restrict
    add_foreign_key :timekeeping_shift_attendances, :timekeeping_scheduled_shifts,
      column: %i[scheduled_shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_shift_attendances_scheduled_shift, on_delete: :restrict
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
