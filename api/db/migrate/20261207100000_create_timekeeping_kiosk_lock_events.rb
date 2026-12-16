# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# Kiosk lockout (p1.08 B1, spec 7.2 and 8.1 M3). Every wrong PIN, pause and
# manager unlock is an append-only row, so the device, company and typed-number
# windows are real rolling counts instead of a counter with a window start. An
# unlock is a new row; counts start after the latest unlock that covers them.
class CreateTimekeepingKioskLockEvents < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_kiosk_lock_events

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :kiosk_device_id
      t.string :kind, null: false
      t.string :scope, null: false
      t.string :code_digest
      t.integer :code_digest_key_version, limit: 2
      t.string :trigger
      t.boolean :requires_manager, null: false, default: false
      t.datetime :paused_until
      t.bigint :actor_user_id
      t.datetime :occurred_at, null: false
      t.datetime :created_at, null: false

      t.index %i[company_id occurred_at], name: :idx_tk_kiosk_lock_events_company_time
      t.index %i[kiosk_device_id occurred_at], where: "kiosk_device_id IS NOT NULL", name: :idx_tk_kiosk_lock_events_device_time
      t.index %i[company_id code_digest occurred_at], where: "code_digest IS NOT NULL", name: :idx_tk_kiosk_lock_events_code_time
      t.index %i[company_id kind scope occurred_at], name: :idx_tk_kiosk_lock_events_kind_scope_time
      t.index :actor_user_id, where: "actor_user_id IS NOT NULL", name: :idx_tk_kiosk_lock_events_actor

      t.check_constraint "kind IN ('failure', 'device_pause', 'company_pause', 'unlock')",
        name: :tk_kiosk_lock_events_kind_check
      t.check_constraint "scope IN ('device', 'company', 'worker_code')",
        name: :tk_kiosk_lock_events_scope_check
      t.check_constraint "kind <> 'failure' OR (kiosk_device_id IS NOT NULL AND scope = 'device')",
        name: :tk_kiosk_lock_events_failure_check
      t.check_constraint "kind <> 'device_pause' OR (kiosk_device_id IS NOT NULL AND scope = 'device' AND trigger IS NOT NULL)",
        name: :tk_kiosk_lock_events_device_pause_check
      t.check_constraint "kind <> 'company_pause' OR (scope = 'company' AND trigger IS NOT NULL)",
        name: :tk_kiosk_lock_events_company_pause_check
      t.check_constraint <<~SQL.squish, name: :tk_kiosk_lock_events_unlock_check
        kind <> 'unlock' OR (actor_user_id IS NOT NULL AND (
          (scope = 'device' AND kiosk_device_id IS NOT NULL) OR scope = 'company'
          OR (scope = 'worker_code' AND code_digest IS NOT NULL)))
      SQL
      t.check_constraint "kind = 'unlock' OR actor_user_id IS NULL",
        name: :tk_kiosk_lock_events_actor_only_unlock_check
      # Explicit IS NOT NULLs: a NULL comparison would let a digest without a
      # key version (or a version without a digest) pass the check.
      t.check_constraint <<~SQL.squish, name: :tk_kiosk_lock_events_code_digest_check
        (code_digest IS NULL AND code_digest_key_version IS NULL) OR
        (code_digest IS NOT NULL AND code_digest_key_version IS NOT NULL
          AND code_digest ~ '^[0-9a-f]{64}$' AND code_digest_key_version >= 1)
      SQL
      t.check_constraint "paused_until IS NULL OR kind IN ('device_pause', 'company_pause')",
        name: :tk_kiosk_lock_events_paused_until_check
      t.check_constraint <<~SQL.squish, name: :tk_kiosk_lock_events_trigger_check
        trigger IS NULL OR trigger IN ('hourly_device', 'daily_device', 'hourly_company', 'daily_company', 'repeat_pause')
      SQL
      t.check_constraint "scope = 'device' OR kiosk_device_id IS NULL",
        name: :tk_kiosk_lock_events_scope_device_check
      # A manager-only pause has no end; an automatic one always has one.
      t.check_constraint "kind NOT IN ('device_pause', 'company_pause') OR (requires_manager = (paused_until IS NULL))",
        name: :tk_kiosk_lock_events_pause_end_check
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    # MATCH SIMPLE: company-wide and worker-number rows have no device.
    add_foreign_key TABLE, :timekeeping_kiosk_devices,
      column: %i[kiosk_device_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_kiosk_lock_events_device, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :actor_user_id, on_delete: :restrict

    add_column :timekeeping_kiosk_devices, :consecutive_pin_failures, :integer, null: false, default: 0
    add_column :timekeeping_kiosk_devices, :pin_retry_not_before, :datetime
    add_column :timekeeping_kiosk_devices, :pause_requires_manager, :boolean, null: false, default: false
    add_check_constraint :timekeeping_kiosk_devices, "consecutive_pin_failures >= 0",
      name: :tk_kiosk_devices_consecutive_check

    execute TimekeepingKioskGuards.lock_events_schema_sql
    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    remove_check_constraint :timekeeping_kiosk_devices, name: :tk_kiosk_devices_consecutive_check
    remove_column :timekeeping_kiosk_devices, :pause_requires_manager
    remove_column :timekeeping_kiosk_devices, :pin_retry_not_before
    remove_column :timekeeping_kiosk_devices, :consecutive_pin_failures

    # Dropping the table drops its triggers, check constraints, foreign keys
    # and RLS policies with it.
    drop_table TABLE
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_kiosk_lock_events()"
  end

  private

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
