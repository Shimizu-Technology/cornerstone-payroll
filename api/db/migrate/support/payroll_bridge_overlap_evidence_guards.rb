# frozen_string_literal: true

module PayrollBridgeOverlapEvidenceGuards
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION validate_payroll_bridge_overlap_head() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM payroll_bridge_overlap_decisions decision
           WHERE decision.id = NEW.decision_id AND decision.company_id = NEW.company_id
             AND decision.payroll_item_id = NEW.payroll_item_id
             AND decision.historical_paycheck_id IS NOT DISTINCT FROM NEW.historical_paycheck_id
        ) THEN
          RAISE EXCEPTION 'Head must match its decision (fk_bridge_overlap_head_target)'
            USING ERRCODE = '23503', CONSTRAINT = 'fk_bridge_overlap_head_target';
        END IF;
        RETURN NULL;
      END;
      $$;

      -- Let the RLS write policy reject cross-tenant rows before checking identity.
      DROP TRIGGER IF EXISTS payroll_bridge_overlap_heads_validate ON payroll_bridge_overlap_heads;
      CREATE TRIGGER payroll_bridge_overlap_heads_validate AFTER INSERT OR UPDATE ON payroll_bridge_overlap_heads
        FOR EACH ROW EXECUTE FUNCTION validate_payroll_bridge_overlap_head();

      -- Retire the projection in the source write's transaction. History stays
      -- append-only, and restoring even unread evidence cannot restore a head.
      CREATE OR REPLACE FUNCTION retire_bridge_overlap_native_heads() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_TABLE_NAME = 'payroll_items' THEN
          IF ROW(OLD.pay_period_id, OLD.check_date, OLD.check_number, OLD.employment_type, OLD.gross_pay, OLD.net_pay,
                 OLD.payroll_reversed_at IS NULL)
              IS DISTINCT FROM ROW(NEW.pay_period_id, NEW.check_date, NEW.check_number, NEW.employment_type, NEW.gross_pay, NEW.net_pay,
                 NEW.payroll_reversed_at IS NULL) THEN
            DELETE FROM payroll_bridge_overlap_heads WHERE company_id = OLD.company_id AND payroll_item_id = OLD.id;
          END IF;
        ELSIF ROW(OLD.pay_date, OLD.status = 'committed', OLD.status IN ('calculated', 'approved'),
                  OLD.correction_status IS NOT DISTINCT FROM 'voided')
            IS DISTINCT FROM ROW(NEW.pay_date, NEW.status = 'committed', NEW.status IN ('calculated', 'approved'),
                  NEW.correction_status IS NOT DISTINCT FROM 'voided') THEN
          DELETE FROM payroll_bridge_overlap_heads head USING payroll_items item
           WHERE item.pay_period_id = OLD.id AND item.company_id = OLD.company_id
             AND head.company_id = item.company_id AND head.payroll_item_id = item.id;
        END IF;
        RETURN NULL;
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_items_retire_bridge_overlap_heads ON payroll_items;
      CREATE TRIGGER payroll_items_retire_bridge_overlap_heads
        AFTER UPDATE OF pay_period_id, check_date, check_number, employment_type, gross_pay, net_pay, payroll_reversed_at ON payroll_items
        FOR EACH ROW EXECUTE FUNCTION retire_bridge_overlap_native_heads();

      DROP TRIGGER IF EXISTS pay_periods_retire_bridge_overlap_heads ON pay_periods;
      CREATE TRIGGER pay_periods_retire_bridge_overlap_heads AFTER UPDATE OF pay_date, status, correction_status ON pay_periods
        FOR EACH ROW EXECUTE FUNCTION retire_bridge_overlap_native_heads();

      CREATE OR REPLACE FUNCTION retire_bridge_overlap_import_heads() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_TABLE_NAME = 'historical_paychecks' THEN
          IF TG_OP = 'UPDATE' AND
              ROW(OLD.employee_id, OLD.historical_import_batch_id, OLD.historical_pay_period_id, OLD.pay_date,
                  OLD.external_key, OLD.source_row_number, OLD.check_number, OLD.gross_pay, OLD.net_pay)
                IS NOT DISTINCT FROM
              ROW(NEW.employee_id, NEW.historical_import_batch_id, NEW.historical_pay_period_id, NEW.pay_date,
                  NEW.external_key, NEW.source_row_number, NEW.check_number, NEW.gross_pay, NEW.net_pay) THEN
            RETURN NULL;
          END IF;
          DELETE FROM payroll_bridge_overlap_heads head USING payroll_bridge_overlap_decisions decision
           WHERE head.decision_id = decision.id AND head.company_id = decision.company_id
             AND (ROW(decision.company_id, decision.employee_id, decision.historical_import_batch_id, decision.tax_year) =
                    ROW(OLD.company_id, OLD.employee_id, OLD.historical_import_batch_id, EXTRACT(YEAR FROM OLD.pay_date)::integer)
               OR ROW(decision.company_id, decision.employee_id, decision.historical_import_batch_id, decision.tax_year) =
                    ROW(NEW.company_id, NEW.employee_id, NEW.historical_import_batch_id, EXTRACT(YEAR FROM NEW.pay_date)::integer));
        ELSIF (OLD.period_type = 'regular') IS DISTINCT FROM (NEW.period_type = 'regular') THEN
          DELETE FROM payroll_bridge_overlap_heads head
            USING payroll_bridge_overlap_decisions decision, historical_paychecks check_row, historical_employee_ytd_balances balance
           WHERE check_row.historical_pay_period_id = OLD.id AND check_row.company_id = OLD.company_id
             AND decision.company_id = check_row.company_id AND decision.employee_id = check_row.employee_id
             AND decision.historical_import_batch_id = check_row.historical_import_batch_id
             AND balance.historical_ytd_bridge_id = decision.historical_ytd_bridge_id AND balance.company_id = decision.company_id
             AND balance.employee_id = decision.employee_id AND balance.tax_year = decision.tax_year
             AND check_row.pay_date BETWEEN make_date(decision.tax_year, 1, 1) AND balance.through_pay_date
             AND head.decision_id = decision.id AND head.company_id = decision.company_id;
        END IF;
        RETURN NULL;
      END;
      $$;

      DROP TRIGGER IF EXISTS historical_paychecks_retire_bridge_overlap_heads ON historical_paychecks;
      CREATE TRIGGER historical_paychecks_retire_bridge_overlap_heads
        AFTER INSERT OR DELETE OR UPDATE OF employee_id, historical_import_batch_id, historical_pay_period_id,
          pay_date, external_key, source_row_number, check_number, gross_pay, net_pay ON historical_paychecks
        FOR EACH ROW EXECUTE FUNCTION retire_bridge_overlap_import_heads();

      DROP TRIGGER IF EXISTS historical_pay_periods_retire_bridge_overlap_heads ON historical_pay_periods;
      CREATE TRIGGER historical_pay_periods_retire_bridge_overlap_heads AFTER UPDATE OF period_type ON historical_pay_periods
        FOR EACH ROW EXECUTE FUNCTION retire_bridge_overlap_import_heads();

      CREATE OR REPLACE FUNCTION retire_bridge_overlap_balance_heads() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        CASE TG_TABLE_NAME
        WHEN 'historical_import_batches' THEN
          IF OLD.status = 'locked' AND NEW.status <> 'locked' THEN
            DELETE FROM payroll_bridge_overlap_heads head USING payroll_bridge_overlap_decisions decision
             WHERE head.decision_id = decision.id AND head.company_id = OLD.company_id
               AND decision.company_id = OLD.company_id AND decision.historical_import_batch_id = OLD.id;
          END IF;
        WHEN 'historical_ytd_bridges' THEN
          IF (NEW.status = 'applied' AND
              (TG_OP = 'INSERT' OR ROW(OLD.status, OLD.revision) IS DISTINCT FROM ROW(NEW.status, NEW.revision))) OR
             (TG_OP = 'UPDATE' AND OLD.status = 'applied' AND NEW.status <> 'applied') THEN
            DELETE FROM payroll_bridge_overlap_heads head USING payroll_bridge_overlap_decisions decision
             WHERE head.decision_id = decision.id AND head.company_id = NEW.company_id
               AND decision.company_id = NEW.company_id AND decision.historical_import_batch_id = NEW.historical_import_batch_id
               AND (decision.historical_ytd_bridge_id = NEW.id OR (NEW.status = 'applied' AND decision.bridge_revision < NEW.revision));
          END IF;
        WHEN 'historical_employee_ytd_balances' THEN
          IF TG_OP = 'DELETE' OR OLD.through_pay_date IS DISTINCT FROM NEW.through_pay_date THEN
            DELETE FROM payroll_bridge_overlap_heads head USING payroll_bridge_overlap_decisions decision
             WHERE head.decision_id = decision.id AND head.company_id = OLD.company_id AND decision.company_id = OLD.company_id
               AND decision.employee_id = OLD.employee_id AND decision.tax_year = OLD.tax_year
               AND decision.historical_ytd_bridge_id = OLD.historical_ytd_bridge_id;
          END IF;
        END CASE;
        RETURN NULL;
      END;
      $$;

      DROP TRIGGER IF EXISTS historical_import_batches_retire_bridge_overlap_heads ON historical_import_batches;
      CREATE TRIGGER historical_import_batches_retire_bridge_overlap_heads AFTER UPDATE OF status ON historical_import_batches
        FOR EACH ROW EXECUTE FUNCTION retire_bridge_overlap_balance_heads();

      DROP TRIGGER IF EXISTS historical_ytd_bridges_retire_bridge_overlap_heads ON historical_ytd_bridges;
      CREATE TRIGGER historical_ytd_bridges_retire_bridge_overlap_heads AFTER INSERT OR UPDATE OF status, revision ON historical_ytd_bridges
        FOR EACH ROW EXECUTE FUNCTION retire_bridge_overlap_balance_heads();

      DROP TRIGGER IF EXISTS historical_employee_ytd_balances_retire_bridge_overlap_heads ON historical_employee_ytd_balances;
      CREATE TRIGGER historical_employee_ytd_balances_retire_bridge_overlap_heads
        AFTER DELETE OR UPDATE OF through_pay_date ON historical_employee_ytd_balances
        FOR EACH ROW EXECUTE FUNCTION retire_bridge_overlap_balance_heads();
    SQL
  end
end
