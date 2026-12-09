# frozen_string_literal: true

# Loan deduction schedules (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.2).
#
# employee_loan_schedule_entries is the append-only ledger that carried
# amounts are derived from, so no row may change or disappear. A payment entry
# names a real loan payment (not an advance, an adjustment or a reversal), for
# no more than that payment's amount, and a reversal names an entry of the
# type it reverses, for its full amount; a payment reversal's loan transaction
# reverses that payment's transaction.
#
# pay_period_loan_schedule_decisions keep their staff answer and reason; after
# insert only the revoke columns can be set, once, and only while the run is a
# draft or calculated run that was never committed. A decision is deleted only
# with its own run, while that run is a draft or calculated run that was never
# approved, unapproved or committed (PayPeriod#deletable_unapproved_run?), and
# the run must be gone when the transaction commits. Both read the run FOR
# SHARE, so a concurrent approve or commit waits for them.
#
# payroll_item_loan_schedule_lines are written, rebuilt and deleted only while
# their run is a draft or calculated run that was never committed, so an
# approved run's lines are frozen. A workflow that changes an approved run's
# paychecks invalidates the approval first (PayPeriod#invalidate_calculation!).
module LoanScheduleGuards
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_employee_loan_schedule_entries()
      RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'employee_loan_schedule_entries are append-only'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS employee_loan_schedule_entries_append_only ON employee_loan_schedule_entries;
      CREATE TRIGGER employee_loan_schedule_entries_append_only
        BEFORE UPDATE OR DELETE ON employee_loan_schedule_entries
        FOR EACH ROW EXECUTE FUNCTION protect_employee_loan_schedule_entries();

      CREATE OR REPLACE FUNCTION check_employee_loan_schedule_entry_links()
      RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        v_transaction_type text;
        v_reverses_transaction_id bigint;
        v_transaction_amount numeric;
        v_target_type text;
        v_target_amount numeric;
        v_target_transaction_id bigint;
      BEGIN
        IF NEW.entry_type = 'payment' AND NEW.loan_transaction_id IS NOT NULL THEN
          SELECT transaction_type, reverses_transaction_id, amount
            INTO v_transaction_type, v_reverses_transaction_id, v_transaction_amount
            FROM loan_transactions WHERE id = NEW.loan_transaction_id FOR SHARE;
          IF NOT FOUND OR v_transaction_type <> 'payment' OR v_reverses_transaction_id IS NOT NULL THEN
            RAISE EXCEPTION 'loan_schedule_entries_payment_transaction_kind: a payment entry must name a loan payment'
              USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.amount > v_transaction_amount THEN
            RAISE EXCEPTION 'loan_schedule_entries_payment_amount: a payment entry can''t exceed its loan payment''s amount'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        IF NEW.entry_type IN ('payment_reversal', 'waiver_reversal') AND NEW.reverses_entry_id IS NOT NULL
          AND NEW.reverses_entry_id IS DISTINCT FROM NEW.id THEN
          SELECT entry_type, amount, loan_transaction_id
            INTO v_target_type, v_target_amount, v_target_transaction_id
            FROM employee_loan_schedule_entries WHERE id = NEW.reverses_entry_id;
          IF NOT FOUND OR v_target_type <> replace(NEW.entry_type, '_reversal', '') OR v_target_amount <> NEW.amount THEN
            RAISE EXCEPTION 'loan_schedule_entries_reversal_target: a reversal must reverse a whole entry of its own type'
              USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.entry_type = 'payment_reversal' AND NEW.loan_transaction_id IS NOT NULL THEN
            SELECT reverses_transaction_id INTO v_reverses_transaction_id
              FROM loan_transactions WHERE id = NEW.loan_transaction_id FOR SHARE;
            IF NOT FOUND OR v_reverses_transaction_id IS DISTINCT FROM v_target_transaction_id THEN
              RAISE EXCEPTION 'loan_schedule_entries_reversal_transaction: a payment reversal must name the reversal of that payment''s loan transaction'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS employee_loan_schedule_entries_links ON employee_loan_schedule_entries;
      CREATE TRIGGER employee_loan_schedule_entries_links
        BEFORE INSERT ON employee_loan_schedule_entries
        FOR EACH ROW EXECUTE FUNCTION check_employee_loan_schedule_entry_links();

      DROP TRIGGER IF EXISTS employee_loan_schedule_entries_no_truncate ON employee_loan_schedule_entries;
      CREATE TRIGGER employee_loan_schedule_entries_no_truncate
        BEFORE TRUNCATE ON employee_loan_schedule_entries
        FOR EACH STATEMENT EXECUTE FUNCTION protect_employee_loan_schedule_entries();

      CREATE OR REPLACE FUNCTION protect_pay_period_loan_schedule_decisions()
      RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        v_status text;
        v_committed_at timestamp;
        v_approved_at timestamp;
        v_unapproved_at timestamp;
      BEGIN
        IF TG_OP = 'UPDATE' THEN
          IF OLD.revoked_at IS NOT NULL THEN
            RAISE EXCEPTION 'A revoked loan schedule decision cannot change'
              USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.id IS DISTINCT FROM OLD.id
            OR NEW.company_id IS DISTINCT FROM OLD.company_id
            OR NEW.pay_period_id IS DISTINCT FROM OLD.pay_period_id
            OR NEW.decision IS DISTINCT FROM OLD.decision
            OR NEW.covers IS DISTINCT FROM OLD.covers
            OR NEW.reason IS DISTINCT FROM OLD.reason
            OR NEW.decided_by_id IS DISTINCT FROM OLD.decided_by_id
            OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
            RAISE EXCEPTION 'Only the revoke fields of a loan schedule decision can change'
              USING ERRCODE = 'check_violation';
          END IF;
          SELECT status, committed_at
            INTO v_status, v_committed_at
            FROM pay_periods WHERE id = OLD.pay_period_id AND company_id = OLD.company_id FOR SHARE;
          IF v_status IN ('draft', 'calculated') AND v_committed_at IS NULL THEN
            RETURN NEW;
          END IF;
          RAISE EXCEPTION 'A loan schedule decision can be revoked only on a draft or calculated payroll that was never committed'
            USING ERRCODE = 'check_violation';
        END IF;

        IF TG_OP = 'DELETE' THEN
          SELECT status, committed_at, approved_at, unapproved_at
            INTO v_status, v_committed_at, v_approved_at, v_unapproved_at
            FROM pay_periods WHERE id = OLD.pay_period_id AND company_id = OLD.company_id FOR SHARE;
          IF v_status IN ('draft', 'calculated') AND v_committed_at IS NULL AND v_approved_at IS NULL
            AND v_unapproved_at IS NULL THEN
            RETURN OLD;
          END IF;
        END IF;

        RAISE EXCEPTION 'Loan schedule decisions are deleted only with a draft or calculated payroll that was never approved'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS pay_period_loan_schedule_decisions_guard ON pay_period_loan_schedule_decisions;
      CREATE TRIGGER pay_period_loan_schedule_decisions_guard
        BEFORE UPDATE OR DELETE ON pay_period_loan_schedule_decisions
        FOR EACH ROW EXECUTE FUNCTION protect_pay_period_loan_schedule_decisions();

      DROP TRIGGER IF EXISTS pay_period_loan_schedule_decisions_no_truncate ON pay_period_loan_schedule_decisions;
      CREATE TRIGGER pay_period_loan_schedule_decisions_no_truncate
        BEFORE TRUNCATE ON pay_period_loan_schedule_decisions
        FOR EACH STATEMENT EXECUTE FUNCTION protect_pay_period_loan_schedule_decisions();

      CREATE OR REPLACE FUNCTION check_pay_period_loan_schedule_decision_deleted_with_run()
      RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF EXISTS (SELECT 1 FROM pay_periods WHERE id = OLD.pay_period_id AND company_id = OLD.company_id) THEN
          RAISE EXCEPTION 'loan_schedule_decisions_deleted_with_run: a loan schedule decision is deleted only with its payroll run'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NULL;
      END;
      $$;

      DROP TRIGGER IF EXISTS pay_period_loan_schedule_decisions_deleted_with_run ON pay_period_loan_schedule_decisions;
      CREATE CONSTRAINT TRIGGER pay_period_loan_schedule_decisions_deleted_with_run
        AFTER DELETE ON pay_period_loan_schedule_decisions
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW EXECUTE FUNCTION check_pay_period_loan_schedule_decision_deleted_with_run();

      CREATE OR REPLACE FUNCTION protect_payroll_item_loan_schedule_lines()
      RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        v_run record;
      BEGIN
        IF TG_OP = 'TRUNCATE' THEN
          RAISE EXCEPTION 'payroll_item_loan_schedule_lines can''t be truncated'
            USING ERRCODE = 'check_violation';
        END IF;

        FOR v_run IN
          SELECT status, committed_at FROM pay_periods
            WHERE (TG_OP <> 'INSERT' AND id = OLD.pay_period_id AND company_id = OLD.company_id)
              OR (TG_OP <> 'DELETE' AND id = NEW.pay_period_id AND company_id = NEW.company_id)
            FOR SHARE
        LOOP
          IF v_run.status NOT IN ('draft', 'calculated') OR v_run.committed_at IS NOT NULL THEN
            RAISE EXCEPTION 'loan_schedule_lines_frozen: loan schedule lines change only on a draft or calculated payroll; invalidate the approval first'
              USING ERRCODE = 'check_violation';
          END IF;
        END LOOP;

        IF TG_OP = 'DELETE' THEN
          RETURN OLD;
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS payroll_item_loan_schedule_lines_freeze ON payroll_item_loan_schedule_lines;
      CREATE TRIGGER payroll_item_loan_schedule_lines_freeze
        BEFORE INSERT OR UPDATE OR DELETE ON payroll_item_loan_schedule_lines
        FOR EACH ROW EXECUTE FUNCTION protect_payroll_item_loan_schedule_lines();

      DROP TRIGGER IF EXISTS payroll_item_loan_schedule_lines_no_truncate ON payroll_item_loan_schedule_lines;
      CREATE TRIGGER payroll_item_loan_schedule_lines_no_truncate
        BEFORE TRUNCATE ON payroll_item_loan_schedule_lines
        FOR EACH STATEMENT EXECUTE FUNCTION protect_payroll_item_loan_schedule_lines();
    SQL
  end

  def self.drop_sql
    <<~SQL
      DROP FUNCTION IF EXISTS protect_employee_loan_schedule_entries();
      DROP FUNCTION IF EXISTS check_employee_loan_schedule_entry_links();
      DROP FUNCTION IF EXISTS protect_pay_period_loan_schedule_decisions();
      DROP FUNCTION IF EXISTS check_pay_period_loan_schedule_decision_deleted_with_run();
      DROP FUNCTION IF EXISTS protect_payroll_item_loan_schedule_lines();
    SQL
  end
end
