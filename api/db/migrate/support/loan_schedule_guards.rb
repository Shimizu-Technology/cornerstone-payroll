# frozen_string_literal: true

# Loan deduction schedules (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.2).
#
# employee_loan_schedule_entries is the append-only ledger that carried
# amounts are derived from, so no row may change or disappear.
#
# pay_period_loan_schedule_decisions keep their staff answer and reason; after
# insert only the revoke columns can be set, once, and only while the run is a
# draft or calculated run that was never committed. A decision is deleted only
# with its own run, while that run is a draft or calculated run that was never
# approved, unapproved or committed (PayPeriod#deletable_unapproved_run?). Both
# read the run FOR SHARE, so a concurrent approve or commit waits for them.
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
    SQL
  end

  def self.drop_sql
    <<~SQL
      DROP FUNCTION IF EXISTS protect_employee_loan_schedule_entries();
      DROP FUNCTION IF EXISTS protect_pay_period_loan_schedule_decisions();
    SQL
  end
end
