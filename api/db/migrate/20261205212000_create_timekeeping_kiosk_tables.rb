# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

class CreateTimekeepingKioskTables < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_kiosk_devices
    timekeeping_kiosk_worker_credentials
    timekeeping_kiosk_sessions
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_kiosk_devices
    create_kiosk_worker_credentials
    create_kiosk_sessions
    execute TimekeepingKioskGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration, "Timekeeping kiosk history must be retained. Revoke kiosks and roll back application code."
    end

    drop_table :timekeeping_kiosk_sessions
    drop_table :timekeeping_kiosk_worker_credentials
    drop_table :timekeeping_kiosk_devices
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_kiosk_session_lifecycle()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_kiosk_credential_lifecycle()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_kiosk_device_lifecycle()"
  end

  private

  def create_kiosk_devices
    create_table :timekeeping_kiosk_devices do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :site_id, null: false
      t.bigint :module_switch_id, null: false
      t.string :name, null: false
      t.string :status, null: false, default: "pending_pairing"
      t.string :pairing_code_digest
      t.datetime :pairing_expires_at
      t.string :device_token_digest
      t.datetime :paired_at
      t.datetime :expires_at
      t.datetime :last_seen_at
      t.integer :failed_pin_attempts, null: false, default: 0
      t.datetime :failed_pin_window_started_at
      t.datetime :pin_locked_until
      t.references :created_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :revoked_at
      t.references :revoked_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :revocation_reason
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_kiosk_devices_tenant_key
      t.index %i[id company_id site_id], unique: true, name: :idx_tk_kiosk_devices_site_key
      t.index %i[company_id site_id status], name: :idx_tk_kiosk_devices_company_site_status
      t.index :pairing_code_digest,
        unique: true,
        where: "pairing_code_digest IS NOT NULL",
        name: :idx_tk_kiosk_devices_pairing_digest
      t.index :device_token_digest,
        unique: true,
        where: "device_token_digest IS NOT NULL",
        name: :idx_tk_kiosk_devices_token_digest
      t.index %i[module_switch_id company_id], name: :idx_tk_kiosk_devices_module_switch

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 120",
        name: :tk_kiosk_devices_name_check
      t.check_constraint "status IN ('pending_pairing', 'paired', 'revoked')",
        name: :tk_kiosk_devices_status_check
      t.check_constraint "failed_pin_attempts >= 0",
        name: :tk_kiosk_devices_failed_pin_check
      t.check_constraint "pairing_code_digest IS NULL OR pairing_code_digest ~ '^[0-9a-f]{64}$'",
        name: :tk_kiosk_devices_pairing_digest_check
      t.check_constraint "device_token_digest IS NULL OR device_token_digest ~ '^[0-9a-f]{64}$'",
        name: :tk_kiosk_devices_token_digest_check
      t.check_constraint "revocation_reason IS NULL OR char_length(btrim(revocation_reason)) <= 240",
        name: :tk_kiosk_devices_revocation_reason_check
      t.check_constraint <<~SQL.squish, name: :tk_kiosk_devices_lifecycle_check
        (
          status = 'pending_pairing'
          AND pairing_code_digest IS NOT NULL
          AND pairing_expires_at IS NOT NULL
          AND device_token_digest IS NULL
          AND paired_at IS NULL
          AND expires_at IS NULL
          AND revoked_at IS NULL
          AND revoked_by_user_id IS NULL
        ) OR (
          status = 'paired'
          AND pairing_code_digest IS NULL
          AND device_token_digest IS NOT NULL
          AND paired_at IS NOT NULL
          AND expires_at IS NOT NULL
          AND expires_at > paired_at
          AND revoked_at IS NULL
          AND revoked_by_user_id IS NULL
        ) OR (
          status = 'revoked'
          AND pairing_code_digest IS NULL
          AND device_token_digest IS NULL
          AND revoked_at IS NOT NULL
          AND revoked_by_user_id IS NOT NULL
        )
      SQL
    end

    add_foreign_key :timekeeping_kiosk_devices, :timekeeping_sites,
      column: %i[site_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_kiosk_devices_site, on_delete: :restrict
    add_foreign_key :timekeeping_kiosk_devices, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_kiosk_devices_module_switch, on_delete: :restrict
  end

  def create_kiosk_worker_credentials
    create_table :timekeeping_kiosk_worker_credentials do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.string :worker_code, null: false
      t.string :pin_verifier, null: false
      t.string :status, null: false, default: "active"
      t.integer :failed_attempts, null: false, default: 0
      t.datetime :failed_window_started_at
      t.datetime :locked_until
      t.references :configured_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :configured_at, null: false
      t.datetime :disabled_at
      t.references :disabled_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_kiosk_creds_tenant_key
      t.index %i[company_id clock_subject_id], unique: true, name: :idx_tk_kiosk_creds_company_subject
      t.index %i[company_id employee_id], unique: true, name: :idx_tk_kiosk_creds_company_employee
      t.index "company_id, lower(btrim(worker_code))",
        unique: true,
        name: :idx_tk_kiosk_creds_company_code

      t.check_constraint "status IN ('active', 'disabled')",
        name: :tk_kiosk_creds_status_check
      t.check_constraint "worker_code ~ '^[A-Z0-9][A-Z0-9-]{1,23}$'",
        name: :tk_kiosk_creds_worker_code_check
      t.check_constraint "char_length(pin_verifier) BETWEEN 32 AND 255",
        name: :tk_kiosk_creds_verifier_check
      t.check_constraint "failed_attempts >= 0",
        name: :tk_kiosk_creds_failed_attempts_check
      t.check_constraint <<~SQL.squish, name: :tk_kiosk_creds_lifecycle_check
        (
          status = 'active'
          AND disabled_at IS NULL
          AND disabled_by_user_id IS NULL
        ) OR (
          status = 'disabled'
          AND disabled_at IS NOT NULL
          AND disabled_by_user_id IS NOT NULL
        )
      SQL
    end

    add_foreign_key :timekeeping_kiosk_worker_credentials, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_kiosk_creds_subject, on_delete: :restrict
  end

  def create_kiosk_sessions
    create_table :timekeeping_kiosk_sessions do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :kiosk_device_id, null: false
      t.bigint :site_id, null: false
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :module_switch_id, null: false
      t.string :session_token_digest
      t.string :status, null: false, default: "active"
      t.datetime :started_at, null: false
      t.datetime :expires_at, null: false
      t.datetime :ended_at
      t.string :ended_reason
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_kiosk_sessions_tenant_key
      t.index %i[id company_id kiosk_device_id clock_subject_id],
        unique: true,
        name: :idx_tk_kiosk_sessions_punch_key
      t.index :session_token_digest,
        unique: true,
        where: "session_token_digest IS NOT NULL",
        name: :idx_tk_kiosk_sessions_token_digest
      t.index %i[company_id kiosk_device_id],
        unique: true,
        where: "status = 'active'",
        name: :idx_tk_kiosk_sessions_one_active_per_device
      t.index %i[company_id clock_subject_id started_at],
        order: { started_at: :desc },
        name: :idx_tk_kiosk_sessions_subject_history
      t.index %i[module_switch_id company_id], name: :idx_tk_kiosk_sessions_module_switch

      t.check_constraint "status IN ('active', 'ended', 'expired', 'revoked')",
        name: :tk_kiosk_sessions_status_check
      t.check_constraint "expires_at > started_at",
        name: :tk_kiosk_sessions_window_check
      t.check_constraint "session_token_digest IS NULL OR session_token_digest ~ '^[0-9a-f]{64}$'",
        name: :tk_kiosk_sessions_token_digest_check
      t.check_constraint "ended_reason IS NULL OR char_length(btrim(ended_reason)) <= 64",
        name: :tk_kiosk_sessions_ended_reason_check
      t.check_constraint <<~SQL.squish, name: :tk_kiosk_sessions_lifecycle_check
        (
          status = 'active'
          AND session_token_digest IS NOT NULL
          AND ended_at IS NULL
        ) OR (
          status IN ('ended', 'expired', 'revoked')
          AND session_token_digest IS NULL
          AND ended_at IS NOT NULL
        )
      SQL
    end

    add_foreign_key :timekeeping_kiosk_sessions, :timekeeping_kiosk_devices,
      column: %i[kiosk_device_id company_id site_id], primary_key: %i[id company_id site_id],
      name: :fk_tk_kiosk_sessions_device, on_delete: :restrict
    add_foreign_key :timekeeping_kiosk_sessions, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_kiosk_sessions_subject, on_delete: :restrict
    add_foreign_key :timekeeping_kiosk_sessions, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_kiosk_sessions_module_switch, on_delete: :restrict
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
