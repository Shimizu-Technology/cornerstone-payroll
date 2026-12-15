# frozen_string_literal: true

# Lets a recovered shift carry its site and work category (#1324). A worker's
# outage recovery and a reviewer's staff-assisted entry both record
# manual_recovery punches, and a work choice record must match its clock-in
# punch's capture channel, so the channel check gains manual_recovery. Like a
# manual_recovery punch, the row names the user who recorded it and no kiosk;
# a staff-assisted row has no worker account link.
#
# Zero new tables, so the RLS table count is unchanged.
class AllowManualRecoveryWorkChoiceRecords < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_work_choice_records
  CHANNEL_CHECK = :tk_work_choice_records_channel_check
  MANUAL_CHECK = :tk_work_choice_records_manual_recovery_check

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"

    remove_check_constraint TABLE, name: CHANNEL_CHECK
    add_check_constraint TABLE, "capture_channel IN ('phone', 'kiosk', 'manual_recovery')", name: CHANNEL_CHECK
    add_check_constraint TABLE,
      "capture_channel <> 'manual_recovery' OR (actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL)",
      name: MANUAL_CHECK
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"

    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE capture_channel = 'manual_recovery')")
      raise ActiveRecord::IrreversibleMigration,
        "Cannot remove the manual_recovery channel while recovered shifts record a work choice."
    end

    remove_check_constraint TABLE, name: MANUAL_CHECK
    remove_check_constraint TABLE, name: CHANNEL_CHECK
    add_check_constraint TABLE, "capture_channel IN ('phone', 'kiosk')", name: CHANNEL_CHECK
  end
end
