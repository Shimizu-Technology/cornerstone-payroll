# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# Kiosk identification setting (p1.08 B2, spec 6.1 and 8.1 M1). One row per
# company; a company without one reads the defaults in KioskSettings.for.
# Companies that already have kiosk credentials get a worker number + PIN
# row, so demo tablets in use keep the sign-in they have.
class CreateTimekeepingKioskSettings < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_kiosk_settings

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.string :identification_mode, null: false, default: "pin_only"
      t.integer :pin_length, null: false, default: 6
      t.string :break_types, array: true, null: false, default: %w[paid_rest unpaid_meal]
      t.bigint :updated_by_user_id
      t.timestamps

      t.index :company_id, unique: true, name: :idx_tk_kiosk_settings_company
      t.index :updated_by_user_id, where: "updated_by_user_id IS NOT NULL", name: :idx_tk_kiosk_settings_updated_by

      t.check_constraint "identification_mode IN ('pin_only', 'worker_code_and_pin')", name: :tk_kiosk_settings_mode_check
      # v1 fixes the PIN length; widening it is a later change.
      t.check_constraint "pin_length = 6", name: :tk_kiosk_settings_pin_length_check
      t.check_constraint "break_types <@ ARRAY['paid_rest', 'unpaid_meal']::varchar[]",
        name: :tk_kiosk_settings_break_types_check
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :updated_by_user_id, on_delete: :restrict

    execute TimekeepingKioskGuards.settings_schema_sql
    backfill_companies_with_credentials
    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    # Dropping the table drops its triggers, check constraints, foreign keys
    # and RLS policies with it.
    drop_table TABLE
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_kiosk_settings()"
  end

  private

  # The credentials table forces RLS, so the read needs row security off or
  # it sees no rows and backfills nothing.
  def backfill_companies_with_credentials
    previous = select_value("SHOW row_security")
    execute "SET LOCAL row_security = off"
    execute <<~SQL.squish
      INSERT INTO #{TABLE} (company_id, identification_mode, pin_length, break_types, created_at, updated_at)
      SELECT DISTINCT company_id, 'worker_code_and_pin', 6, ARRAY['paid_rest', 'unpaid_meal']::varchar[], now(), now()
      FROM timekeeping_kiosk_worker_credentials
      ON CONFLICT (company_id) DO NOTHING
    SQL
    execute "SET LOCAL row_security = #{connection.quote(previous)}"
  end

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
