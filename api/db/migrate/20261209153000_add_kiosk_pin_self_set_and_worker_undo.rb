# frozen_string_literal: true

require_relative "support/timekeeping_phone_clock_guards"
require_relative "support/timekeeping_breaks_and_recovery_guards"
require_relative "support/timekeeping_kiosk_guards"

# Adds:
# 1. pin_self_set_pending on timekeeping_kiosk_worker_credentials so an admin can
#    invite a worker to set their own kiosk PIN ("Let them set it") without
#    stranding them or exposing a usable placeholder verifier.
# 2. Durable, audited worker undo metadata on timekeeping_shifts,
#    timekeeping_breaks, and timekeeping_punches so kiosk punches save at tap
#    time and can be cleanly undone within the immediate undo window.
#
# Zero new tables — RLS table count remains unchanged.
class AddKioskPinSelfSetAndWorkerUndo < ActiveRecord::Migration[8.1]
  def up
    add_column :timekeeping_kiosk_worker_credentials, :pin_self_set_pending, :boolean, default: false, null: false
    add_check_constraint :timekeeping_kiosk_worker_credentials,
      "pin_self_set_pending = false OR (pin_lookup_digest IS NULL AND pin_lookup_key_version IS NULL)",
      name: :tk_kiosk_creds_self_set_pending_check

    # --- timekeeping_shifts ---
    add_column :timekeeping_shifts, :undone_at, :datetime
    add_column :timekeeping_shifts, :undone_action_key, :string, limit: 128
    add_column :timekeeping_shifts, :undo_reopened_at, :datetime
    add_column :timekeeping_shifts, :undo_reopened_action_key, :string, limit: 128

    add_index :timekeeping_shifts, %i[company_id clock_subject_id undone_action_key],
      unique: true,
      where: "undone_action_key IS NOT NULL",
      name: :idx_timekeeping_shifts_scoped_undone_key

    remove_check_constraint :timekeeping_shifts, name: :timekeeping_shifts_status_check
    add_check_constraint :timekeeping_shifts,
      "status IN ('working', 'on_break', 'completed', 'undone')",
      name: :timekeeping_shifts_status_check

    remove_check_constraint :timekeeping_shifts, name: :timekeeping_shifts_lifecycle_check
    add_check_constraint :timekeeping_shifts, <<~SQL.squish, name: :timekeeping_shifts_lifecycle_check
      (
        status IN ('working', 'on_break')
        AND clocked_out_at IS NULL
        AND clock_out_work_date IS NULL
        AND worked_seconds IS NULL
        AND undone_at IS NULL
        AND undone_action_key IS NULL
      ) OR (
        status = 'completed'
        AND clocked_out_at IS NOT NULL
        AND clock_out_work_date IS NOT NULL
        AND clocked_out_at >= clocked_in_at
        AND clock_out_work_date >= clock_in_work_date
        AND worked_seconds IS NOT NULL
        AND worked_seconds >= 0
        AND undone_at IS NULL
        AND undone_action_key IS NULL
      ) OR (
        status = 'undone'
        AND clocked_out_at = clocked_in_at
        AND clock_out_work_date = clock_in_work_date
        AND worked_seconds = 0
        AND paid_break_seconds = 0
        AND unpaid_break_seconds = 0
        AND undone_at IS NOT NULL
        AND undone_at >= clocked_in_at
        AND undone_action_key IS NOT NULL
        AND char_length(btrim(undone_action_key)) BETWEEN 1 AND 128
      )
    SQL

    add_check_constraint :timekeeping_shifts, <<~SQL.squish, name: :timekeeping_shifts_undo_reopened_check
      (undo_reopened_at IS NULL AND undo_reopened_action_key IS NULL)
      OR (
        undo_reopened_at IS NOT NULL
        AND undo_reopened_at >= clocked_in_at
        AND undo_reopened_action_key IS NOT NULL
        AND char_length(btrim(undo_reopened_action_key)) BETWEEN 1 AND 128
      )
    SQL

    # --- timekeeping_breaks ---
    add_column :timekeeping_breaks, :undone_at, :datetime
    add_column :timekeeping_breaks, :undone_action_key, :string, limit: 128
    add_column :timekeeping_breaks, :undo_reopened_at, :datetime
    add_column :timekeeping_breaks, :undo_reopened_action_key, :string, limit: 128

    add_index :timekeeping_breaks, %i[company_id clock_subject_id undone_action_key],
      unique: true,
      where: "undone_action_key IS NOT NULL",
      name: :idx_timekeeping_breaks_scoped_undone_key

    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_status_check
    add_check_constraint :timekeeping_breaks,
      "status IN ('active', 'completed', 'undone')",
      name: :timekeeping_breaks_status_check

    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_lifecycle_check
    add_check_constraint :timekeeping_breaks, <<~SQL.squish, name: :timekeeping_breaks_lifecycle_check
      (
        status = 'active'
        AND ended_at IS NULL
        AND end_work_date IS NULL
        AND duration_seconds IS NULL
        AND end_action_key IS NULL
        AND end_capture_channel IS NULL
        AND qualifying_unpaid_meal = false
        AND fully_relieved IS DISTINCT FROM true
        AND undone_at IS NULL
        AND undone_action_key IS NULL
      ) OR (
        status = 'completed'
        AND ended_at IS NOT NULL
        AND end_work_date IS NOT NULL
        AND ended_at >= started_at
        AND end_work_date >= start_work_date
        AND duration_seconds IS NOT NULL
        AND duration_seconds >= 0
        AND duration_seconds::numeric = floor(EXTRACT(epoch FROM ended_at - started_at))
        AND end_action_key IS NOT NULL
        AND undone_at IS NULL
        AND undone_action_key IS NULL
      ) OR (
        status = 'undone'
        AND ended_at = started_at
        AND end_work_date = start_work_date
        AND duration_seconds = 0
        AND end_action_key IS NULL
        AND end_capture_channel IS NULL
        AND paid = false
        AND qualifying_unpaid_meal = false
        AND fully_relieved IS NULL
        AND undone_at IS NOT NULL
        AND undone_at >= started_at
        AND undone_action_key IS NOT NULL
        AND char_length(btrim(undone_action_key)) BETWEEN 1 AND 128
      )
    SQL

    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_compensation_check
    add_check_constraint :timekeeping_breaks, <<~SQL.squish, name: :timekeeping_breaks_compensation_check
      status = 'undone' OR (
        (
          (break_type NOT IN ('paid_rest', 'on_duty_meal'))
          OR (paid = true AND qualifying_unpaid_meal = false)
        )
        AND (break_type <> 'on_duty_meal' OR fully_relieved IS DISTINCT FROM true)
        AND (
          qualifying_unpaid_meal = false
          OR (
            break_type = 'unpaid_meal'
            AND status = 'completed'
            AND fully_relieved IS TRUE
            AND (ended_at - started_at) >= INTERVAL '30 minutes'
            AND duration_seconds >= 1800
            AND paid = false
          )
        )
        AND (
          break_type <> 'unpaid_meal'
          OR status <> 'completed'
          OR (
            qualifying_unpaid_meal = (fully_relieved IS TRUE AND (ended_at - started_at) >= INTERVAL '30 minutes')
            AND paid = (NOT (fully_relieved IS TRUE AND (ended_at - started_at) >= INTERVAL '30 minutes'))
          )
        )
      )
    SQL

    add_check_constraint :timekeeping_breaks, <<~SQL.squish, name: :timekeeping_breaks_undo_reopened_check
      (undo_reopened_at IS NULL AND undo_reopened_action_key IS NULL)
      OR (
        undo_reopened_at IS NOT NULL
        AND undo_reopened_at >= started_at
        AND undo_reopened_action_key IS NOT NULL
        AND char_length(btrim(undo_reopened_action_key)) BETWEEN 1 AND 128
      )
    SQL

    # --- timekeeping_punches ---
    add_column :timekeeping_punches, :undone_at, :datetime
    add_column :timekeeping_punches, :undone_action_key, :string, limit: 128

    add_check_constraint :timekeeping_punches, <<~SQL.squish, name: :timekeeping_punches_undone_check
      (undone_at IS NULL AND undone_action_key IS NULL)
      OR (
        undone_at IS NOT NULL
        AND undone_at >= occurred_at
        AND undone_action_key IS NOT NULL
        AND char_length(btrim(undone_action_key)) BETWEEN 1 AND 128
      )
    SQL

    remove_index :timekeeping_punches, name: :idx_timekeeping_punches_shift_type
    add_index :timekeeping_punches, %i[company_id shift_id punch_type],
      unique: true,
      where: "undone_at IS NULL",
      name: :idx_timekeeping_punches_shift_type

    add_index :timekeeping_punches, %i[company_id clock_subject_id undone_action_key],
      unique: true,
      where: "undone_action_key IS NOT NULL",
      name: :idx_timekeeping_punches_scoped_undone_key

    # Refresh lifecycle/evidence trigger functions with worker undo support.
    execute TimekeepingPhoneClockGuards.schema_sql(include_worker_undo: true)
    execute TimekeepingBreaksAndRecoveryGuards.schema_sql(include_kiosk: true, include_worker_undo: true)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)
    execute <<~SQL
      LOCK TABLE timekeeping_punches, timekeeping_breaks, timekeeping_shifts, timekeeping_kiosk_worker_credentials
        IN ACCESS EXCLUSIVE MODE
    SQL

    retained = select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_shifts WHERE status = 'undone' OR undo_reopened_at IS NOT NULL)") ||
      select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_breaks WHERE status = 'undone' OR undo_reopened_at IS NOT NULL)") ||
      select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_punches WHERE undone_at IS NOT NULL)") ||
      select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_kiosk_worker_credentials WHERE pin_self_set_pending = true)")
    if retained
      raise ActiveRecord::IrreversibleMigration,
        "Cannot roll back kiosk PIN self-set / worker undo schema while undo or self-set rows exist."
    end

    execute TimekeepingPhoneClockGuards.schema_sql
    execute TimekeepingBreaksAndRecoveryGuards.schema_sql(include_kiosk: true)

    remove_index :timekeeping_punches, name: :idx_timekeeping_punches_scoped_undone_key
    remove_index :timekeeping_punches, name: :idx_timekeeping_punches_shift_type
    add_index :timekeeping_punches, %i[company_id shift_id punch_type],
      unique: true,
      name: :idx_timekeeping_punches_shift_type
    remove_check_constraint :timekeeping_punches, name: :timekeeping_punches_undone_check
    remove_column :timekeeping_punches, :undone_action_key
    remove_column :timekeeping_punches, :undone_at

    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_undo_reopened_check
    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_compensation_check
    add_check_constraint :timekeeping_breaks, <<~SQL.squish, name: :timekeeping_breaks_compensation_check
      (
        (break_type NOT IN ('paid_rest', 'on_duty_meal'))
        OR (paid = true AND qualifying_unpaid_meal = false)
      )
      AND (break_type <> 'on_duty_meal' OR fully_relieved IS DISTINCT FROM true)
      AND (
        qualifying_unpaid_meal = false
        OR (
          break_type = 'unpaid_meal'
          AND status = 'completed'
          AND fully_relieved IS TRUE
          AND (ended_at - started_at) >= INTERVAL '30 minutes'
          AND duration_seconds >= 1800
          AND paid = false
        )
      )
      AND (
        break_type <> 'unpaid_meal'
        OR status <> 'completed'
        OR (
          qualifying_unpaid_meal = (fully_relieved IS TRUE AND (ended_at - started_at) >= INTERVAL '30 minutes')
          AND paid = (NOT (fully_relieved IS TRUE AND (ended_at - started_at) >= INTERVAL '30 minutes'))
        )
      )
    SQL
    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_lifecycle_check
    add_check_constraint :timekeeping_breaks, <<~SQL.squish, name: :timekeeping_breaks_lifecycle_check
      (
        status = 'active'
        AND ended_at IS NULL
        AND end_work_date IS NULL
        AND duration_seconds IS NULL
        AND end_action_key IS NULL
        AND qualifying_unpaid_meal = false
        AND fully_relieved IS DISTINCT FROM true
      ) OR (
        status = 'completed'
        AND ended_at IS NOT NULL
        AND end_work_date IS NOT NULL
        AND ended_at >= started_at
        AND end_work_date >= start_work_date
        AND duration_seconds IS NOT NULL
        AND duration_seconds >= 0
        AND duration_seconds::numeric = floor(EXTRACT(epoch FROM ended_at - started_at))
        AND end_action_key IS NOT NULL
      )
    SQL
    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_status_check
    add_check_constraint :timekeeping_breaks,
      "status IN ('active', 'completed')",
      name: :timekeeping_breaks_status_check
    remove_index :timekeeping_breaks, name: :idx_timekeeping_breaks_scoped_undone_key
    remove_column :timekeeping_breaks, :undo_reopened_action_key
    remove_column :timekeeping_breaks, :undo_reopened_at
    remove_column :timekeeping_breaks, :undone_action_key
    remove_column :timekeeping_breaks, :undone_at

    remove_check_constraint :timekeeping_shifts, name: :timekeeping_shifts_undo_reopened_check
    remove_check_constraint :timekeeping_shifts, name: :timekeeping_shifts_lifecycle_check
    add_check_constraint :timekeeping_shifts, <<~SQL.squish, name: :timekeeping_shifts_lifecycle_check
      (
        status IN ('working', 'on_break')
        AND clocked_out_at IS NULL
        AND clock_out_work_date IS NULL
        AND worked_seconds IS NULL
      ) OR (
        status = 'completed'
        AND clocked_out_at IS NOT NULL
        AND clock_out_work_date IS NOT NULL
        AND clocked_out_at >= clocked_in_at
        AND clock_out_work_date >= clock_in_work_date
        AND worked_seconds IS NOT NULL
        AND worked_seconds >= 0
      )
    SQL
    remove_check_constraint :timekeeping_shifts, name: :timekeeping_shifts_status_check
    add_check_constraint :timekeeping_shifts,
      "status IN ('working', 'on_break', 'completed')",
      name: :timekeeping_shifts_status_check
    remove_index :timekeeping_shifts, name: :idx_timekeeping_shifts_scoped_undone_key
    remove_column :timekeeping_shifts, :undo_reopened_action_key
    remove_column :timekeeping_shifts, :undo_reopened_at
    remove_column :timekeeping_shifts, :undone_action_key
    remove_column :timekeeping_shifts, :undone_at

    remove_check_constraint :timekeeping_kiosk_worker_credentials, name: :tk_kiosk_creds_self_set_pending_check
    remove_column :timekeeping_kiosk_worker_credentials, :pin_self_set_pending
  end
end
