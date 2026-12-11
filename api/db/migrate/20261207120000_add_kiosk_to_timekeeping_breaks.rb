# frozen_string_literal: true

require_relative "support/timekeeping_breaks_and_recovery_guards"
require_relative "support/timekeeping_kiosk_guards"

# Kiosk breaks (p1.08 B3, spec 8.1 M4). A kiosk break has no actor user and
# names its tablet and session with the same 4-column session key the other
# kiosk evidence tables use. The device index is built concurrently in M4b and
# the four NOT VALID checks are validated in M4c.
class AddKioskToTimekeepingBreaks < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_breaks

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    change_column_null TABLE, :actor_user_id, true
    add_column TABLE, :kiosk_device_id, :bigint
    add_column TABLE, :kiosk_session_id, :bigint
    # Null on rows written before this migration.
    add_column TABLE, :end_capture_channel, :string

    add_foreign_key TABLE, :timekeeping_kiosk_devices,
      column: %i[kiosk_device_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_breaks_kiosk_device, on_delete: :restrict
    add_foreign_key TABLE, :timekeeping_kiosk_sessions,
      column: %i[kiosk_session_id company_id kiosk_device_id clock_subject_id],
      primary_key: %i[id company_id kiosk_device_id clock_subject_id],
      name: :fk_timekeeping_breaks_kiosk_session, on_delete: :restrict

    remove_check_constraint TABLE, name: :timekeeping_breaks_channel_check
    add_check_constraint TABLE, "capture_channel IN ('phone', 'manual_recovery', 'kiosk')",
      name: :timekeeping_breaks_channel_check
    # Phone and manual-recovery breaks can't carry kiosk ids.
    remove_check_constraint TABLE, name: :timekeeping_breaks_phone_link_check
    add_check_constraint TABLE,
      "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL " \
      "AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL)",
      name: :timekeeping_breaks_phone_link_check, validate: false
    add_check_constraint TABLE,
      "capture_channel <> 'manual_recovery' OR (kiosk_device_id IS NULL AND kiosk_session_id IS NULL)",
      name: :timekeeping_breaks_manual_no_kiosk_check, validate: false
    add_check_constraint TABLE,
      "capture_channel <> 'kiosk' OR (kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL " \
      "AND employee_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL)",
      name: :timekeeping_breaks_kiosk_check, validate: false
    # Keeps today's guarantee for phone and manual-recovery rows.
    add_check_constraint TABLE, "capture_channel = 'kiosk' OR actor_user_id IS NOT NULL",
      name: :timekeeping_breaks_actor_check, validate: false
    add_check_constraint TABLE,
      "end_capture_channel IS NULL OR end_capture_channel IN ('phone', 'manual_recovery', 'kiosk')",
      name: :timekeeping_breaks_end_channel_check

    execute TimekeepingBreaksAndRecoveryGuards.schema_sql(
      include_kiosk: true,
      include_worker_undo: column_exists?(TABLE, :undone_at)
    )
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    execute TimekeepingBreaksAndRecoveryGuards.schema_sql(
      include_worker_undo: column_exists?(TABLE, :undone_at)
    )

    remove_check_constraint TABLE, name: :timekeeping_breaks_end_channel_check
    remove_check_constraint TABLE, name: :timekeeping_breaks_actor_check
    remove_check_constraint TABLE, name: :timekeeping_breaks_kiosk_check
    remove_check_constraint TABLE, name: :timekeeping_breaks_manual_no_kiosk_check
    remove_check_constraint TABLE, name: :timekeeping_breaks_phone_link_check
    add_check_constraint TABLE,
      "capture_channel <> 'phone' OR (employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL)",
      name: :timekeeping_breaks_phone_link_check
    remove_check_constraint TABLE, name: :timekeeping_breaks_channel_check
    add_check_constraint TABLE, "capture_channel IN ('phone', 'manual_recovery')",
      name: :timekeeping_breaks_channel_check

    remove_foreign_key TABLE, name: :fk_timekeeping_breaks_kiosk_session
    remove_foreign_key TABLE, name: :fk_timekeeping_breaks_kiosk_device
    remove_column TABLE, :end_capture_channel
    remove_column TABLE, :kiosk_session_id
    remove_column TABLE, :kiosk_device_id
    change_column_null TABLE, :actor_user_id, false
  end
end
