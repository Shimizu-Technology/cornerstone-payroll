# frozen_string_literal: true

# Lets a recovered shift carry its site and work category (#1324). A worker's
# outage recovery and a reviewer's staff-assisted entry both record
# manual_recovery punches, and a work choice record must match its clock-in
# punch's capture channel, so the channel check gains manual_recovery. Like a
# manual_recovery punch, the row names the user who recorded it and no kiosk;
# a staff-assisted row has no worker account link.
#
# Each changed check is added NOT VALID in a brief transaction and validated
# in its own (SHARE UPDATE EXCLUSIVE, so writers keep working), each step
# under a 5s lock_timeout with row security off, and each skipped when a rerun
# after an interruption finds it already done. Rolling back refuses while any
# recovered shift records a manual_recovery choice. A narrowed check left by
# an interrupted rollback is dropped on either path, so a rerun heals.
#
# Zero new tables, so the RLS table count is unchanged.
class AllowManualRecoveryWorkChoiceRecords < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :timekeeping_work_choice_records
  CHANNEL_CHECK = "tk_work_choice_records_channel_check"
  MANUAL_CHECK = "tk_work_choice_records_manual_recovery_check"
  NARROW_TMP = "tk_work_choice_records_channel_narrow_tmp"
  WIDE_EXPR = "capture_channel IN ('phone', 'kiosk', 'manual_recovery')"
  NARROW_EXPR = "capture_channel IN ('phone', 'kiosk')"
  MANUAL_EXPR = "capture_channel <> 'manual_recovery' OR (actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL)"

  def up
    locked_step do
      remove_check_constraint TABLE, name: NARROW_TMP if check_exists?(NARROW_TMP)
      unless check_exists?(MANUAL_CHECK)
        remove_check_constraint TABLE, name: CHANNEL_CHECK if check_exists?(CHANNEL_CHECK)
        add_check_constraint TABLE, WIDE_EXPR, name: CHANNEL_CHECK, validate: false
        add_check_constraint TABLE, MANUAL_EXPR, name: MANUAL_CHECK, validate: false
      end
    end
    [ CHANNEL_CHECK, MANUAL_CHECK ].each do |name|
      locked_step { validate_check_constraint TABLE, name: name unless validated?(name) }
    end
  end

  def down
    locked_step do
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE capture_channel = 'manual_recovery')")
        raise ActiveRecord::IrreversibleMigration,
          "Cannot remove the manual_recovery channel while recovered shifts record a work choice."
      end

      add_check_constraint TABLE, NARROW_EXPR, name: NARROW_TMP, validate: false unless check_exists?(NARROW_TMP)
    end
    begin
      locked_step { validate_check_constraint TABLE, name: NARROW_TMP unless validated?(NARROW_TMP) }
      locked_step do
        remove_check_constraint TABLE, name: MANUAL_CHECK if check_exists?(MANUAL_CHECK)
        remove_check_constraint TABLE, name: CHANNEL_CHECK if check_exists?(CHANNEL_CHECK)
        execute "ALTER TABLE #{TABLE} RENAME CONSTRAINT #{connection.quote_column_name(NARROW_TMP)} " \
          "TO #{connection.quote_column_name(CHANNEL_CHECK)}"
      end
    rescue StandardError => error
      # The widened checks are still in place; drop the narrowed one so the
      # table is as `up` left it.
      locked_step { remove_check_constraint TABLE, name: NARROW_TMP if check_exists?(NARROW_TMP) }
      raise unless error.is_a?(ActiveRecord::StatementInvalid) && error.cause.is_a?(PG::CheckViolation)

      raise ActiveRecord::IrreversibleMigration,
        "Cannot remove the manual_recovery channel while recovered shifts record a work choice."
    end
  end

  private

  def locked_step
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      yield
    end
  end

  def check_exists?(name)
    connection.select_value(<<~SQL.squish)
      SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = '#{TABLE}'::regclass AND conname = #{connection.quote(name)})
    SQL
  end

  def validated?(name)
    connection.select_value(<<~SQL.squish) == true
      SELECT convalidated FROM pg_constraint WHERE conrelid = '#{TABLE}'::regclass AND conname = #{connection.quote(name)}
    SQL
  end
end
