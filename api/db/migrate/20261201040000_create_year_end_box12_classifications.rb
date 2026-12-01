# frozen_string_literal: true

class CreateYearEndBox12Classifications < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_index :historical_employee_ytd_balances, %i[id company_id],
      unique: true, if_not_exists: true, name: "idx_historical_ytd_balances_tenant_key"

    create_table :year_end_box12_classifications do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.references :employee, null: false, index: false
      t.integer :tax_year, null: false
      t.string :source_scope, null: false
      t.bigint :payroll_item_id
      t.bigint :historical_paycheck_id
      t.bigint :historical_employee_ytd_balance_id
      t.decimal :cash_tips_reported, precision: 15, scale: 2
      t.decimal :qualified_overtime_compensation, precision: 15, scale: 2
      t.string :classification_method, null: false
      t.text :evidence_reference, null: false
      t.string :source_evidence_digest, null: false
      t.references :reviewed_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: true
      t.string :reviewed_by_name, null: false
      t.string :reviewed_by_email, null: false
      t.string :reviewed_by_role, null: false
      t.datetime :reviewed_at, null: false
      t.timestamps null: false

      t.index %i[company_id tax_year employee_id],
        name: "idx_year_end_box12_company_year_employee"
      t.index %i[company_id tax_year payroll_item_id],
        unique: true, where: "payroll_item_id IS NOT NULL",
        name: "idx_year_end_box12_unique_payroll_item"
      t.index %i[company_id tax_year historical_paycheck_id],
        unique: true, where: "historical_paycheck_id IS NOT NULL",
        name: "idx_year_end_box12_unique_historical_paycheck"
      t.index %i[company_id tax_year historical_employee_ytd_balance_id],
        unique: true, where: "historical_employee_ytd_balance_id IS NOT NULL",
        name: "idx_year_end_box12_unique_historical_balance"

      t.check_constraint "tax_year BETWEEN 2026 AND 2200",
        name: "year_end_box12_classifications_tax_year_check"
      t.check_constraint <<~SQL.squish, name: "year_end_box12_classifications_source_scope_shape"
        CASE
        WHEN source_scope = 'payroll_item' THEN payroll_item_id IS NOT NULL AND historical_paycheck_id IS NULL AND historical_employee_ytd_balance_id IS NULL
        WHEN source_scope = 'historical_paycheck' THEN historical_paycheck_id IS NOT NULL AND payroll_item_id IS NULL AND historical_employee_ytd_balance_id IS NULL
        WHEN source_scope = 'historical_balance' THEN historical_employee_ytd_balance_id IS NOT NULL AND payroll_item_id IS NULL AND historical_paycheck_id IS NULL
        ELSE FALSE END
      SQL
      t.check_constraint "cash_tips_reported IS NOT NULL OR qualified_overtime_compensation IS NOT NULL",
        name: "year_end_box12_classifications_amount_present"
      t.check_constraint(
        "classification_method IN ('pos_tender_reconciliation', 'flsa_workweek_recalculation', 'source_payroll_review', 'verified_nonqualifying_zero', 'service_charge_wage_reclassification', 'employer_attestation')",
        name: "year_end_box12_classifications_method_check"
      )
      t.check_constraint "char_length(btrim(evidence_reference)) BETWEEN 5 AND 2000",
        name: "year_end_box12_classifications_evidence_length"
      t.check_constraint "source_evidence_digest ~ '^[0-9a-f]{64}$'",
        name: "year_end_box12_classifications_digest_format"
    end

    add_foreign_key :year_end_box12_classifications, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_year_end_box12_employee_tenant"
    add_foreign_key :year_end_box12_classifications, :payroll_items,
      column: %i[payroll_item_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_year_end_box12_payroll_item_tenant"
    add_foreign_key :year_end_box12_classifications, :historical_paychecks,
      column: %i[historical_paycheck_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_year_end_box12_historical_paycheck_tenant"
    add_foreign_key :year_end_box12_classifications, :historical_employee_ytd_balances,
      column: %i[historical_employee_ytd_balance_id company_id], primary_key: %i[id company_id],
      on_delete: :restrict, name: "fk_year_end_box12_historical_balance_tenant"

    execute <<~SQL
      CREATE OR REPLACE FUNCTION validate_year_end_box12_classification_integrity()
      RETURNS trigger AS $$
      DECLARE
        target_batch_id bigint;
      BEGIN
        IF NEW.source_scope = 'payroll_item' THEN
          IF NOT EXISTS (
            SELECT 1 FROM payroll_items pi
            JOIN pay_periods pp ON pp.id = pi.pay_period_id
            WHERE pi.id = NEW.payroll_item_id
              AND pi.company_id = NEW.company_id
              AND pi.employee_id = NEW.employee_id
              AND pp.company_id = NEW.company_id
              AND EXTRACT(YEAR FROM pp.pay_date)::integer = NEW.tax_year
          ) THEN
            RAISE EXCEPTION 'Box 12 classification payroll_item must match company, employee, and tax year'
              USING ERRCODE = 'check_violation';
          END IF;
        ELSIF NEW.source_scope = 'historical_paycheck' THEN
          SELECT hp.historical_import_batch_id INTO target_batch_id
          FROM historical_paychecks hp
          WHERE hp.id = NEW.historical_paycheck_id
            AND hp.company_id = NEW.company_id
            AND hp.employee_id = NEW.employee_id
            AND EXTRACT(YEAR FROM hp.pay_date)::integer = NEW.tax_year;

          IF target_batch_id IS NULL THEN
            RAISE EXCEPTION 'Box 12 classification historical_paycheck must match company, employee, and tax year'
              USING ERRCODE = 'check_violation';
          END IF;

          IF EXISTS (
            SELECT 1 FROM year_end_box12_classifications existing
            JOIN historical_employee_ytd_balances hyb ON hyb.id = existing.historical_employee_ytd_balance_id
            JOIN historical_ytd_bridges br ON br.id = hyb.historical_ytd_bridge_id
            WHERE existing.company_id = NEW.company_id
              AND existing.employee_id = NEW.employee_id
              AND existing.tax_year = NEW.tax_year
              AND existing.source_scope = 'historical_balance'
              AND br.historical_import_batch_id = target_batch_id
              AND existing.id IS DISTINCT FROM NEW.id
          ) THEN
            RAISE EXCEPTION 'Box 12 classification cannot overlap a reviewed historical balance in the same import batch'
              USING ERRCODE = 'check_violation';
          END IF;
        ELSIF NEW.source_scope = 'historical_balance' THEN
          SELECT br.historical_import_batch_id INTO target_batch_id
          FROM historical_employee_ytd_balances hyb
          JOIN historical_ytd_bridges br ON br.id = hyb.historical_ytd_bridge_id
          WHERE hyb.id = NEW.historical_employee_ytd_balance_id
            AND hyb.company_id = NEW.company_id
            AND hyb.employee_id = NEW.employee_id
            AND hyb.tax_year = NEW.tax_year;

          IF target_batch_id IS NULL THEN
            RAISE EXCEPTION 'Box 12 classification historical_balance must match company, employee, and tax year'
              USING ERRCODE = 'check_violation';
          END IF;

          IF EXISTS (
            SELECT 1 FROM year_end_box12_classifications existing
            JOIN historical_paychecks hp ON hp.id = existing.historical_paycheck_id
            WHERE existing.company_id = NEW.company_id
              AND existing.employee_id = NEW.employee_id
              AND existing.tax_year = NEW.tax_year
              AND existing.source_scope = 'historical_paycheck'
              AND hp.historical_import_batch_id = target_batch_id
              AND existing.id IS DISTINCT FROM NEW.id
          ) THEN
            RAISE EXCEPTION 'Box 12 classification cannot overlap reviewed historical paychecks in the same import batch'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;

      DROP TRIGGER IF EXISTS year_end_box12_classifications_integrity ON year_end_box12_classifications;
      CREATE TRIGGER year_end_box12_classifications_integrity
      BEFORE INSERT OR UPDATE ON year_end_box12_classifications
      FOR EACH ROW EXECUTE FUNCTION validate_year_end_box12_classification_integrity();
    SQL

    stage_company_policy!
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "DROP TRIGGER IF EXISTS year_end_box12_classifications_integrity ON year_end_box12_classifications"
    execute "DROP FUNCTION IF EXISTS validate_year_end_box12_classification_integrity()"
    drop_table :year_end_box12_classifications
    remove_index :historical_employee_ytd_balances, name: "idx_historical_ytd_balances_tenant_key", if_exists: true
  end

  private

  def stage_company_policy!
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'year_end_box12_classifications', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")

    execute "ALTER TABLE year_end_box12_classifications ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE year_end_box12_classifications FORCE ROW LEVEL SECURITY"
  end
end
