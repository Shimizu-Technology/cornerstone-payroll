# frozen_string_literal: true

class CreatePayrollRunReceipts < ActiveRecord::Migration[8.1]
  TABLE = :payroll_run_receipts

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.references :company, null: false, index: true, foreign_key: { on_delete: :restrict }
      t.bigint :pay_period_id, null: false
      t.string :receipt_number, null: false
      t.string :run_kind, null: false
      t.integer :review_revision
      t.string :review_calculation_checksum
      t.jsonb :snapshot, null: false, default: {}
      t.boolean :enqueue_staff_notification, null: false, default: false
      t.jsonb :staff_notification_plan, null: false, default: {}
      t.datetime :issued_at, null: false
      t.timestamps

      t.index :pay_period_id, unique: true, name: :idx_payroll_run_receipts_pay_period_unique
      t.index %i[company_id pay_period_id], unique: true, name: :idx_payroll_run_receipts_company_pay_period_unique
      t.index %i[company_id receipt_number], unique: true, name: :idx_payroll_run_receipts_company_receipt_number_unique
      t.index %i[company_id issued_at], name: :idx_payroll_run_receipts_company_issued_at
      t.index %i[company_id id], where: "enqueue_staff_notification = true", name: :idx_payroll_run_receipts_pending_notify

      t.check_constraint "run_kind IN ('regular', 'off_cycle', 'corrective_paycheck')",
        name: :payroll_run_receipts_run_kind_check
      t.check_constraint "receipt_number ~ '^RCP-[0-9]{4}-[0-9]{4,}$'",
        name: :payroll_run_receipts_receipt_number_format
      t.check_constraint "jsonb_typeof(snapshot) = 'object'",
        name: :payroll_run_receipts_snapshot_object
      t.check_constraint "jsonb_typeof(staff_notification_plan) = 'object'",
        name: :payroll_run_receipts_staff_notification_plan_object
    end

    add_foreign_key TABLE, :pay_periods,
      column: %i[pay_period_id company_id],
      primary_key: %i[id company_id],
      name: :fk_payroll_run_receipts_pay_period_tenant,
      on_delete: :restrict

    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_payroll_run_receipt_mutation()
      RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'payroll_run_receipts are append-only'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_run_receipts_append_only ON payroll_run_receipts;
      CREATE TRIGGER payroll_run_receipts_append_only
        BEFORE UPDATE OR DELETE ON payroll_run_receipts
        FOR EACH ROW EXECUTE FUNCTION prevent_payroll_run_receipt_mutation();
    SQL

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'payroll_run_receipts', NULL, NULL, false)"
    if enforced
      execute "ALTER TABLE payroll_run_receipts ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE payroll_run_receipts FORCE ROW LEVEL SECURITY"
    end
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    if table_exists?(TABLE)
      execute "LOCK TABLE payroll_run_receipts IN ACCESS EXCLUSIVE MODE"
      if connection.select_value("SELECT EXISTS (SELECT 1 FROM payroll_run_receipts)")
        raise ActiveRecord::IrreversibleMigration,
          "Committed payroll run receipts exist and must be retained."
      end
    end

    execute <<~SQL
      DROP TRIGGER IF EXISTS payroll_run_receipts_append_only ON payroll_run_receipts;
      DROP FUNCTION IF EXISTS prevent_payroll_run_receipt_mutation();
    SQL
    drop_table TABLE, if_exists: true
  end
end
