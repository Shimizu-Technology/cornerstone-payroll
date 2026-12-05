# frozen_string_literal: true

class ExtendTimekeepingClockForKiosk < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    extend_punches_up
    extend_clock_actions_up
    extend_work_choice_records_up
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE timekeeping_work_choice_records, timekeeping_clock_actions, timekeeping_punches IN ACCESS EXCLUSIVE MODE"

    has_kiosk_rows = %w[timekeeping_punches timekeeping_clock_actions timekeeping_work_choice_records].any? do |table|
      connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table} WHERE capture_channel = 'kiosk' OR kiosk_device_id IS NOT NULL)")
    end
    if has_kiosk_rows
      raise ActiveRecord::IrreversibleMigration, "Kiosk punch history must be retained. Roll back application code instead."
    end

    extend_work_choice_records_down
    extend_clock_actions_down
    extend_punches_down
  end

  private

  def extend_punches_up
    change_column_null :timekeeping_punches, :actor_user_id, true
    add_column :timekeeping_punches, :kiosk_device_id, :bigint
    add_column :timekeeping_punches, :kiosk_session_id, :bigint

    add_index :timekeeping_punches,
      %i[id company_id clock_subject_id shift_id punch_type capture_channel client_action_key],
      unique: true,
      name: :idx_tk_punches_action_identity_key
    add_index :timekeeping_punches,
      %i[id company_id kiosk_device_id kiosk_session_id],
      unique: true,
      name: :idx_tk_punches_kiosk_key
    add_index :timekeeping_punches,
      %i[company_id kiosk_device_id],
      where: "kiosk_device_id IS NOT NULL",
      name: :idx_tk_punches_company_kiosk_device

    remove_check_constraint :timekeeping_punches, name: :timekeeping_punches_channel_check
    remove_check_constraint :timekeeping_punches, name: :timekeeping_punches_phone_link_check

    add_check_constraint :timekeeping_punches,
      "capture_channel IN ('phone', 'manual_recovery', 'kiosk')",
      name: :timekeeping_punches_channel_check
    add_check_constraint :timekeeping_punches,
      "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL AND actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL)",
      name: :timekeeping_punches_phone_link_check
    add_check_constraint :timekeeping_punches,
      "capture_channel <> 'manual_recovery' OR (actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL)",
      name: :timekeeping_punches_manual_recovery_check
    add_check_constraint :timekeeping_punches,
      "capture_channel <> 'kiosk' OR (kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL AND employee_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL)",
      name: :timekeeping_punches_kiosk_check

    add_foreign_key :timekeeping_punches, :timekeeping_kiosk_devices,
      column: %i[kiosk_device_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_punches_kiosk_device, on_delete: :restrict
    add_foreign_key :timekeeping_punches, :timekeeping_kiosk_sessions,
      column: %i[kiosk_session_id company_id kiosk_device_id clock_subject_id],
      primary_key: %i[id company_id kiosk_device_id clock_subject_id],
      name: :fk_timekeeping_punches_kiosk_session, on_delete: :restrict
  end

  def extend_clock_actions_up
    change_column_null :timekeeping_clock_actions, :actor_user_id, true
    add_column :timekeeping_clock_actions, :kiosk_device_id, :bigint
    add_column :timekeeping_clock_actions, :kiosk_session_id, :bigint

    add_index :timekeeping_clock_actions,
      %i[company_id kiosk_device_id],
      where: "kiosk_device_id IS NOT NULL",
      name: :idx_tk_clock_actions_company_kiosk_device

    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_channel_check
    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_phone_link_check

    add_check_constraint :timekeeping_clock_actions,
      "capture_channel IN ('phone', 'manual_recovery', 'employer_review', 'kiosk')",
      name: :timekeeping_clock_actions_channel_check
    add_check_constraint :timekeeping_clock_actions,
      "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL AND actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL)",
      name: :timekeeping_clock_actions_phone_link_check
    add_check_constraint :timekeeping_clock_actions,
      "capture_channel NOT IN ('manual_recovery', 'employer_review') OR (actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL)",
      name: :timekeeping_clock_actions_non_kiosk_actor_check
    add_check_constraint :timekeeping_clock_actions,
      "capture_channel <> 'kiosk' OR (kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL AND employee_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL)",
      name: :timekeeping_clock_actions_kiosk_check

    add_foreign_key :timekeeping_clock_actions, :timekeeping_kiosk_devices,
      column: %i[kiosk_device_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_clock_actions_kiosk_device, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :timekeeping_kiosk_sessions,
      column: %i[kiosk_session_id company_id kiosk_device_id clock_subject_id],
      primary_key: %i[id company_id kiosk_device_id clock_subject_id],
      name: :fk_timekeeping_clock_actions_kiosk_session, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :timekeeping_punches,
      column: %i[punch_id company_id clock_subject_id shift_id action_type capture_channel action_key],
      primary_key: %i[id company_id clock_subject_id shift_id punch_type capture_channel client_action_key],
      name: :fk_timekeeping_clock_actions_punch_identity, on_delete: :restrict
    add_foreign_key :timekeeping_clock_actions, :timekeeping_punches,
      column: %i[punch_id company_id kiosk_device_id kiosk_session_id],
      primary_key: %i[id company_id kiosk_device_id kiosk_session_id],
      name: :fk_timekeeping_clock_actions_punch_kiosk, on_delete: :restrict
  end

  def extend_work_choice_records_up
    change_column_null :timekeeping_work_choice_records, :actor_user_id, true
    change_column_null :timekeeping_work_choice_records, :employee_account_link_id, true
    add_column :timekeeping_work_choice_records, :kiosk_device_id, :bigint
    add_column :timekeeping_work_choice_records, :kiosk_session_id, :bigint

    remove_check_constraint :timekeeping_work_choice_records, name: :tk_work_choice_records_channel_check

    add_check_constraint :timekeeping_work_choice_records,
      "capture_channel IN ('phone', 'kiosk')",
      name: :tk_work_choice_records_channel_check
    add_check_constraint :timekeeping_work_choice_records,
      "capture_channel <> 'phone' OR (actor_user_id IS NOT NULL AND employee_account_link_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL)",
      name: :tk_work_choice_records_phone_check
    add_check_constraint :timekeeping_work_choice_records,
      "capture_channel <> 'kiosk' OR (kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL)",
      name: :tk_work_choice_records_kiosk_check

    add_foreign_key :timekeeping_work_choice_records, :timekeeping_kiosk_devices,
      column: %i[kiosk_device_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_work_choice_records_kiosk_device, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_kiosk_sessions,
      column: %i[kiosk_session_id company_id kiosk_device_id clock_subject_id],
      primary_key: %i[id company_id kiosk_device_id clock_subject_id],
      name: :fk_tk_work_choice_records_kiosk_session, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_punches,
      column: %i[punch_id company_id clock_subject_id shift_id punch_type capture_channel client_action_key],
      primary_key: %i[id company_id clock_subject_id shift_id punch_type capture_channel client_action_key],
      name: :fk_tk_work_choice_records_punch_identity, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_punches,
      column: %i[punch_id company_id kiosk_device_id kiosk_session_id],
      primary_key: %i[id company_id kiosk_device_id kiosk_session_id],
      name: :fk_tk_work_choice_records_punch_kiosk, on_delete: :restrict
  end

  def extend_work_choice_records_down
    remove_foreign_key :timekeeping_work_choice_records, name: :fk_tk_work_choice_records_punch_kiosk
    remove_foreign_key :timekeeping_work_choice_records, name: :fk_tk_work_choice_records_punch_identity
    remove_foreign_key :timekeeping_work_choice_records, name: :fk_tk_work_choice_records_kiosk_session
    remove_foreign_key :timekeeping_work_choice_records, name: :fk_tk_work_choice_records_kiosk_device
    remove_check_constraint :timekeeping_work_choice_records, name: :tk_work_choice_records_kiosk_check
    remove_check_constraint :timekeeping_work_choice_records, name: :tk_work_choice_records_phone_check
    remove_check_constraint :timekeeping_work_choice_records, name: :tk_work_choice_records_channel_check
    add_check_constraint :timekeeping_work_choice_records,
      "capture_channel = 'phone'",
      name: :tk_work_choice_records_channel_check
    remove_column :timekeeping_work_choice_records, :kiosk_session_id
    remove_column :timekeeping_work_choice_records, :kiosk_device_id
    change_column_null :timekeeping_work_choice_records, :employee_account_link_id, false
    change_column_null :timekeeping_work_choice_records, :actor_user_id, false
  end

  def extend_clock_actions_down
    remove_foreign_key :timekeeping_clock_actions, name: :fk_timekeeping_clock_actions_punch_kiosk
    remove_foreign_key :timekeeping_clock_actions, name: :fk_timekeeping_clock_actions_punch_identity
    remove_foreign_key :timekeeping_clock_actions, name: :fk_timekeeping_clock_actions_kiosk_session
    remove_foreign_key :timekeeping_clock_actions, name: :fk_timekeeping_clock_actions_kiosk_device
    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_kiosk_check
    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_non_kiosk_actor_check
    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_phone_link_check
    remove_check_constraint :timekeeping_clock_actions, name: :timekeeping_clock_actions_channel_check
    add_check_constraint :timekeeping_clock_actions,
      "capture_channel IN ('phone', 'manual_recovery', 'employer_review')",
      name: :timekeeping_clock_actions_channel_check
    add_check_constraint :timekeeping_clock_actions,
      "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL)",
      name: :timekeeping_clock_actions_phone_link_check
    remove_index :timekeeping_clock_actions, name: :idx_tk_clock_actions_company_kiosk_device
    remove_column :timekeeping_clock_actions, :kiosk_session_id
    remove_column :timekeeping_clock_actions, :kiosk_device_id
    change_column_null :timekeeping_clock_actions, :actor_user_id, false
  end

  def extend_punches_down
    remove_foreign_key :timekeeping_punches, name: :fk_timekeeping_punches_kiosk_session
    remove_foreign_key :timekeeping_punches, name: :fk_timekeeping_punches_kiosk_device
    remove_check_constraint :timekeeping_punches, name: :timekeeping_punches_kiosk_check
    remove_check_constraint :timekeeping_punches, name: :timekeeping_punches_manual_recovery_check
    remove_check_constraint :timekeeping_punches, name: :timekeeping_punches_phone_link_check
    remove_check_constraint :timekeeping_punches, name: :timekeeping_punches_channel_check
    add_check_constraint :timekeeping_punches,
      "capture_channel IN ('phone', 'manual_recovery')",
      name: :timekeeping_punches_channel_check
    add_check_constraint :timekeeping_punches,
      "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL)",
      name: :timekeeping_punches_phone_link_check
    remove_index :timekeeping_punches, name: :idx_tk_punches_company_kiosk_device
    remove_index :timekeeping_punches, name: :idx_tk_punches_kiosk_key
    remove_index :timekeeping_punches, name: :idx_tk_punches_action_identity_key
    remove_column :timekeeping_punches, :kiosk_session_id
    remove_column :timekeeping_punches, :kiosk_device_id
    change_column_null :timekeeping_punches, :actor_user_id, false
  end
end
