# frozen_string_literal: true

# Accounting re-keying measurement log (M4.5 p3.05, #873). Staff log how long
# re-keying a committed payroll into the client's accounting system took and
# how many errors they caught, so a future GL journal export is judged on real
# data. Writes need payroll.register_import on; rows stay readable after it is
# turned off.
class CreateAccountingHandoffMeasurements < ActiveRecord::Migration[8.1]
  TABLE = :accounting_handoff_measurements

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id
      t.string :target_system, null: false, default: "quickbooks"
      t.integer :minutes_spent, null: false
      t.integer :error_count, null: false, default: 0
      t.text :error_notes
      t.bigint :recorded_by_id, null: false
      t.datetime :recorded_at, null: false
      t.timestamps

      t.index %i[company_id recorded_at], name: :idx_accounting_handoff_measurements_company_recorded
      t.index %i[company_id pay_period_id], name: :idx_accounting_handoff_measurements_company_pay_period
      t.index :recorded_by_id, name: :idx_accounting_handoff_measurements_recorded_by

      t.check_constraint "char_length(btrim(target_system)) BETWEEN 1 AND 64",
        name: :accounting_handoff_measurements_target_system_check
      t.check_constraint "minutes_spent > 0 AND minutes_spent <= 10080",
        name: :accounting_handoff_measurements_minutes_check
      t.check_constraint "error_count >= 0 AND error_count <= 10000",
        name: :accounting_handoff_measurements_error_count_check
      t.check_constraint "error_notes IS NULL OR char_length(error_notes) <= 2000",
        name: :accounting_handoff_measurements_error_notes_check
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    # MATCH SIMPLE: a session logged without a pay period has no run.
    add_foreign_key TABLE, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_accounting_handoff_measurements_pay_period_tenant, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :recorded_by_id, on_delete: :restrict

    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")
      raise ActiveRecord::IrreversibleMigration,
        "Logged re-keying sessions must be retained. Turn off the module switch and roll back application code instead."
    end

    # Dropping the table drops its check constraints, foreign keys and RLS
    # policies with it.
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
