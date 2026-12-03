# frozen_string_literal: true

require_relative "support/payroll_bridge_overlap_evidence_guards"

class CreatePayrollBridgeOverlapDecisions < ActiveRecord::Migration[8.1]
  DECISIONS = :payroll_bridge_overlap_decisions
  HEADS = :payroll_bridge_overlap_heads

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_decisions
    create_heads
    install_guards
    execute PayrollBridgeOverlapEvidenceGuards.schema_sql

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    [ DECISIONS, HEADS ].each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Opening balance review history must be retained"
  end

  private

  def create_decisions
    create_table DECISIONS do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.bigint :payroll_item_id, null: false
      t.bigint :historical_import_batch_id, null: false
      t.bigint :historical_ytd_bridge_id, null: false
      t.integer :bridge_revision, null: false
      t.integer :tax_year, null: false
      t.bigint :historical_paycheck_id
      t.bigint :reviewed_paycheck_ids, array: true, default: [], null: false
      t.bigint :supersedes_id
      t.references :recorded_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :recorded_by_name, null: false
      t.string :disposition, null: false
      t.text :reason, null: false
      t.string :evidence_digest, null: false
      t.jsonb :evidence, null: false
      t.datetime :created_at, null: false
      t.index %i[company_id tax_year employee_id], name: :idx_bridge_overlap_decisions_company_year
      t.index %i[payroll_item_id historical_import_batch_id], name: :idx_bridge_overlap_decisions_chain
      t.index %i[payroll_item_id historical_import_batch_id], name: :idx_bridge_overlap_decisions_root, unique: true, where: "supersedes_id IS NULL"
      t.index %i[id company_id payroll_item_id historical_import_batch_id], name: :idx_bridge_overlap_decisions_chain_key, unique: true
      t.index %i[id company_id], unique: true
      t.index %i[id company_id payroll_item_id historical_paycheck_id], name: :idx_bridge_overlap_decisions_target_key, unique: true
      t.index :supersedes_id, unique: true
      t.check_constraint <<~SQL.squish, name: :bridge_overlap_decision_shape
        disposition IN ('distinct', 'duplicate', 'pending')
        AND (disposition = 'duplicate') = (historical_paycheck_id IS NOT NULL)
        AND (disposition = 'distinct' OR cardinality(reviewed_paycheck_ids) = 0)
        AND (supersedes_id IS NULL OR supersedes_id < id)
        AND evidence_digest ~ '^[0-9a-f]{64}$' AND jsonb_typeof(evidence) = 'object'
        AND char_length(btrim(reason)) BETWEEN 1 AND 2000
      SQL
    end

    add_foreign_key DECISIONS, :payroll_items,
      column: %i[payroll_item_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_bridge_overlap_native_identity, on_delete: :restrict
    add_foreign_key DECISIONS, :historical_paychecks,
      column: %i[historical_paycheck_id company_id employee_id historical_import_batch_id],
      primary_key: %i[id company_id employee_id historical_import_batch_id], name: :fk_bridge_overlap_import_identity, on_delete: :restrict
    add_foreign_key DECISIONS, :historical_ytd_bridges,
      column: %i[historical_ytd_bridge_id company_id historical_import_batch_id bridge_revision],
      primary_key: %i[id company_id historical_import_batch_id revision], name: :fk_bridge_overlap_revision, on_delete: :restrict
    add_foreign_key DECISIONS, DECISIONS,
      column: %i[supersedes_id company_id payroll_item_id historical_import_batch_id],
      primary_key: %i[id company_id payroll_item_id historical_import_batch_id], name: :fk_bridge_overlap_supersedes, on_delete: :restrict
  end

  def create_heads
    create_table HEADS, primary_key: :decision_id, id: :bigint do |t|
      t.bigint :company_id, null: false
      t.bigint :payroll_item_id, null: false
      t.bigint :historical_paycheck_id
      t.index :company_id
      t.index :payroll_item_id
      t.index :historical_paycheck_id, unique: true, where: "historical_paycheck_id IS NOT NULL", name: :idx_bridge_overlap_active_duplicate
      t.index :payroll_item_id, unique: true, where: "historical_paycheck_id IS NOT NULL", name: :idx_bridge_overlap_active_native
    end
    add_foreign_key HEADS, DECISIONS, column: %i[decision_id company_id], primary_key: %i[id company_id],
      name: :fk_bridge_overlap_head_decision, on_delete: :restrict
    add_foreign_key HEADS, DECISIONS, column: %i[decision_id company_id payroll_item_id historical_paycheck_id],
      primary_key: %i[id company_id payroll_item_id historical_paycheck_id], name: :fk_bridge_overlap_head_target, on_delete: :restrict
  end

  def install_guards
    execute <<~SQL
      CREATE OR REPLACE FUNCTION validate_payroll_bridge_overlap_decision() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        cutoff date;
      BEGIN
        SELECT balance.through_pay_date INTO cutoff
          FROM historical_employee_ytd_balances balance
          JOIN historical_ytd_bridges bridge ON bridge.id = balance.historical_ytd_bridge_id
          JOIN historical_import_batches batch ON batch.id = bridge.historical_import_batch_id
          JOIN payroll_items item ON item.id = NEW.payroll_item_id
          JOIN pay_periods period ON period.id = item.pay_period_id
         WHERE balance.historical_ytd_bridge_id = NEW.historical_ytd_bridge_id
           AND balance.company_id = NEW.company_id AND balance.employee_id = NEW.employee_id AND balance.tax_year = NEW.tax_year
           AND bridge.status = 'applied' AND batch.status = 'locked'
           AND NOT EXISTS (
             SELECT 1 FROM historical_ytd_bridges later
              WHERE later.historical_import_batch_id = batch.id AND later.status = 'applied' AND later.revision > bridge.revision
           )
           AND EXTRACT(YEAR FROM period.pay_date) = NEW.tax_year
           AND LEAST(item.check_date, period.pay_date) <= balance.through_pay_date;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'Paycheck is outside the current opening balance' USING ERRCODE = '23514';
        END IF;

        IF NEW.historical_paycheck_id IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM historical_paychecks check_row
          JOIN historical_pay_periods period ON period.id = check_row.historical_pay_period_id
          WHERE check_row.id = NEW.historical_paycheck_id AND period.period_type = 'regular'
            AND check_row.pay_date BETWEEN make_date(NEW.tax_year, 1, 1) AND cutoff
        ) THEN
          RAISE EXCEPTION 'Duplicate target must be a paycheck in the opening balance' USING ERRCODE = '23514';
        END IF;

        IF NEW.disposition = 'distinct' AND (
          NEW.reviewed_paycheck_ids IS DISTINCT FROM ARRAY(
            SELECT id FROM historical_paychecks
            WHERE company_id = NEW.company_id AND employee_id = NEW.employee_id
              AND historical_import_batch_id = NEW.historical_import_batch_id
              AND pay_date BETWEEN make_date(NEW.tax_year, 1, 1) AND make_date(NEW.tax_year, 12, 31)
            ORDER BY id
          )
        ) THEN
          RAISE EXCEPTION 'Distinct decisions must identify the reviewed imported paychecks' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE FUNCTION project_payroll_bridge_overlap_head() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        DELETE FROM payroll_bridge_overlap_heads WHERE decision_id = NEW.supersedes_id AND company_id = NEW.company_id;
        INSERT INTO payroll_bridge_overlap_heads (decision_id, company_id, payroll_item_id, historical_paycheck_id)
          VALUES (NEW.id, NEW.company_id, NEW.payroll_item_id, NEW.historical_paycheck_id);
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_bridge_overlap_decisions_validate ON payroll_bridge_overlap_decisions;
      CREATE TRIGGER payroll_bridge_overlap_decisions_validate BEFORE INSERT ON payroll_bridge_overlap_decisions
        FOR EACH ROW EXECUTE FUNCTION validate_payroll_bridge_overlap_decision();

      DROP TRIGGER IF EXISTS payroll_bridge_overlap_decisions_project ON payroll_bridge_overlap_decisions;
      CREATE TRIGGER payroll_bridge_overlap_decisions_project AFTER INSERT ON payroll_bridge_overlap_decisions
        FOR EACH ROW EXECUTE FUNCTION project_payroll_bridge_overlap_head();

      DROP TRIGGER IF EXISTS payroll_bridge_overlap_decisions_append_only ON payroll_bridge_overlap_decisions;
      CREATE TRIGGER payroll_bridge_overlap_decisions_append_only BEFORE UPDATE OR DELETE ON payroll_bridge_overlap_decisions
        FOR EACH ROW EXECUTE FUNCTION prevent_check_evidence_mutation();

      DROP TRIGGER IF EXISTS payroll_bridge_overlap_decisions_no_truncate ON payroll_bridge_overlap_decisions;
      CREATE TRIGGER payroll_bridge_overlap_decisions_no_truncate BEFORE TRUNCATE ON payroll_bridge_overlap_decisions
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_check_evidence_mutation();
    SQL
  end
end
