# frozen_string_literal: true

# Lets a worker switch work category mid-shift on the shared kiosk (AP-2,
# AIRE parity). A kiosk switch has no signed-in user: like a kiosk punch it
# names the tablet and the worker's kiosk session instead, so the row gains
# kiosk_device_id and kiosk_session_id (tenant-scoped composite keys; the
# session key also pins the device and the worker), actor_user_id becomes
# nullable, and the channel check gains 'kiosk'. Two checks keep the two
# shapes apart: a kiosk row names a device and session and no user or account
# link (and always the worker); any other row names its user and no kiosk.
#
# Each changed check is added NOT VALID in a brief transaction and validated
# in its own (SHARE UPDATE EXCLUSIVE, so writers keep working), each step
# under a 5s lock_timeout with row security off, and each step is skipped when
# a rerun after an interruption finds it already done. Rolling back refuses
# while any kiosk switch exists.
#
# Zero new tables, so the RLS table count is unchanged.
class AllowKioskWorkCategorySwitches < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :timekeeping_work_category_switches
  CHANNEL_CHECK = "tk_category_switches_channel_check"
  KIOSK_CHECK = "tk_category_switches_kiosk_check"
  NON_KIOSK_CHECK = "tk_category_switches_non_kiosk_check"
  WIDE_EXPR = "capture_channel IN ('phone', 'manual_recovery', 'kiosk')"
  NARROW_EXPR = "capture_channel IN ('phone', 'manual_recovery')"
  KIOSK_EXPR = "capture_channel <> 'kiosk' OR (actor_user_id IS NULL AND employee_account_link_id IS NULL " \
    "AND employee_id IS NOT NULL AND kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL)"
  NON_KIOSK_EXPR = "capture_channel = 'kiosk' OR (actor_user_id IS NOT NULL AND kiosk_device_id IS NULL " \
    "AND kiosk_session_id IS NULL)"
  DEVICE_FK = "fk_tk_category_switches_kiosk_device"
  SESSION_FK = "fk_tk_category_switches_kiosk_session"
  DEVICE_INDEX = "idx_tk_category_switches_kiosk_device"
  SESSION_INDEX = "idx_tk_category_switches_kiosk_session"
  REFUSAL = "Cannot remove the kiosk channel while kiosk work category switches exist."

  def up
    locked_step do
      add_column TABLE, :kiosk_device_id, :bigint unless column_exists?(TABLE, :kiosk_device_id)
      add_column TABLE, :kiosk_session_id, :bigint unless column_exists?(TABLE, :kiosk_session_id)
    end
    # The columns are new and empty, so the keys check no rows.
    locked_step do
      unless foreign_key_exists?(TABLE, name: DEVICE_FK)
        add_foreign_key TABLE, :timekeeping_kiosk_devices, column: [ :kiosk_device_id, :company_id ],
          primary_key: [ :id, :company_id ], name: DEVICE_FK, on_delete: :restrict
      end
      unless foreign_key_exists?(TABLE, name: SESSION_FK)
        add_foreign_key TABLE, :timekeeping_kiosk_sessions,
          column: [ :kiosk_session_id, :company_id, :kiosk_device_id, :clock_subject_id ],
          primary_key: [ :id, :company_id, :kiosk_device_id, :clock_subject_id ], name: SESSION_FK, on_delete: :restrict
      end
    end
    add_index TABLE, :kiosk_device_id, name: DEVICE_INDEX, where: "kiosk_device_id IS NOT NULL",
      algorithm: :concurrently, if_not_exists: true
    add_index TABLE, :kiosk_session_id, name: SESSION_INDEX, where: "kiosk_session_id IS NOT NULL",
      algorithm: :concurrently, if_not_exists: true
    locked_step do
      change_column_null TABLE, :actor_user_id, true
      unless check_exists?(KIOSK_CHECK)
        remove_check_constraint TABLE, name: CHANNEL_CHECK if check_exists?(CHANNEL_CHECK)
        add_check_constraint TABLE, WIDE_EXPR, name: CHANNEL_CHECK, validate: false
        add_check_constraint TABLE, NON_KIOSK_EXPR, name: NON_KIOSK_CHECK, validate: false unless check_exists?(NON_KIOSK_CHECK)
        add_check_constraint TABLE, KIOSK_EXPR, name: KIOSK_CHECK, validate: false
      end
    end
    [ CHANNEL_CHECK, NON_KIOSK_CHECK, KIOSK_CHECK ].each do |name|
      locked_step { validate_check_constraint TABLE, name: name unless validated?(name) }
    end
  end

  def down
    locked_step do
      # Blocks new switches until this transaction ends, so none can slip in
      # between the check and the narrowing below.
      execute "LOCK TABLE #{TABLE} IN SHARE ROW EXCLUSIVE MODE"
      raise ActiveRecord::IrreversibleMigration, REFUSAL if connection.select_value(
        "SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE capture_channel = 'kiosk' OR actor_user_id IS NULL)"
      )

      remove_check_constraint TABLE, name: KIOSK_CHECK if check_exists?(KIOSK_CHECK)
      remove_check_constraint TABLE, name: NON_KIOSK_CHECK if check_exists?(NON_KIOSK_CHECK)
      remove_check_constraint TABLE, name: CHANNEL_CHECK if check_exists?(CHANNEL_CHECK)
      add_check_constraint TABLE, NARROW_EXPR, name: CHANNEL_CHECK
      change_column_null TABLE, :actor_user_id, false
      remove_foreign_key TABLE, name: SESSION_FK if foreign_key_exists?(TABLE, name: SESSION_FK)
      remove_foreign_key TABLE, name: DEVICE_FK if foreign_key_exists?(TABLE, name: DEVICE_FK)
      remove_index TABLE, name: SESSION_INDEX, if_exists: true
      remove_index TABLE, name: DEVICE_INDEX, if_exists: true
      remove_column TABLE, :kiosk_session_id if column_exists?(TABLE, :kiosk_session_id)
      remove_column TABLE, :kiosk_device_id if column_exists?(TABLE, :kiosk_device_id)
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
