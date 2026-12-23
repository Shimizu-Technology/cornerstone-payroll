# frozen_string_literal: true

# AIRE kiosk PIN carry-over (Dec 22 decision). AIRE workers keep the kiosk
# PIN they already know when AIRE moves to Payroll's kiosk. Each row holds one
# worker's AIRE bcrypt digest and AIRE lookup hash for a limited window; the
# first good sign-in turns it into a normal Payroll credential (scrypt plus
# Payroll lookup) and deletes the row. Nothing here is a PIN: the lookup hash
# can only be recomputed with AIRE's own key, which Payroll reads from
# AIRE_LEGACY_PIN_LOOKUP_KEY during the window (docs/runbooks/AIRE_KIOSK_PIN_CARRYOVER.md).
#
# Additive only: one new company-scoped table (RLS, EXPECT_RLS +1) and one
# boolean on timekeeping_kiosk_worker_credentials that marks a PIN carried
# over from AIRE, which may be 4 to 8 digits long.
class CreateTimekeepingKioskLegacyPins < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_kiosk_legacy_pins

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :employee_id, null: false
      t.string :source, null: false
      t.string :source_user_id, null: false
      t.string :pin_digest, null: false
      t.string :lookup_hash, null: false
      t.datetime :expires_at, null: false
      t.bigint :imported_by_user_id, null: false
      t.timestamps

      t.index %i[company_id employee_id], unique: true, name: :idx_tk_kiosk_legacy_pins_employee
      t.index %i[company_id lookup_hash], unique: true, name: :idx_tk_kiosk_legacy_pins_lookup
      t.index %i[company_id source source_user_id], unique: true, name: :idx_tk_kiosk_legacy_pins_source_user
      t.index %i[company_id expires_at], name: :idx_tk_kiosk_legacy_pins_expiry
      t.index :employee_id, name: :idx_tk_kiosk_legacy_pins_employee_fk
      t.index :imported_by_user_id, name: :idx_tk_kiosk_legacy_pins_importer

      t.check_constraint "source IN ('aire_services')", name: :tk_kiosk_legacy_pins_source_check
      t.check_constraint "char_length(btrim(source_user_id)) BETWEEN 1 AND 64", name: :tk_kiosk_legacy_pins_source_user_check
      # bcrypt (has_secure_password): $2a$/$2b$/$2y$, two-digit cost, 53 characters of salt and hash.
      t.check_constraint "pin_digest ~ '^\\$2[aby]\\$(0[4-9]|1[0-5])\\$[./A-Za-z0-9]{53}$'", name: :tk_kiosk_legacy_pins_digest_check
      t.check_constraint "lookup_hash ~ '^[0-9a-f]{64}$'", name: :tk_kiosk_legacy_pins_lookup_check
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_kiosk_legacy_pins_employee, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :imported_by_user_id, on_delete: :restrict

    add_column :timekeeping_kiosk_worker_credentials, :legacy_pin_carried_over, :boolean, null: false, default: false

    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_column :timekeeping_kiosk_worker_credentials, :legacy_pin_carried_over
    # Dropping the table drops its constraints, foreign keys and RLS policies.
    drop_table TABLE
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
