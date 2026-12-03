# frozen_string_literal: true

class ValidateCheckReconciliationEventInserts < ActiveRecord::Migration[8.1]
  def up
    TenantScope.as_system(reason: "Install the check reconciliation insert guard") do
      execute "SET LOCAL lock_timeout = '5s'"
      execute <<~'SQL'
        CREATE OR REPLACE FUNCTION validate_check_reconciliation_event_insert()
        RETURNS trigger AS $$
        DECLARE
          -- Rails blank? also recognizes Unicode whitespace. Ruby String#strip
          -- trims only ASCII whitespace for the minimum reason length.
          ascii_space constant text := E' \t\n\x0b\f\r';
          blank_space constant text := ascii_space || U&'\0085\00A0\1680\2000\2001\2002\2003\2004\2005\2006\2007\2008\2009\200A\2028\2029\202F\205F\3000';
          source_period_id bigint;
          source_number text;
          source_amount numeric;
          source_voided boolean;
          source_issued boolean;
          source_method text;
          issued_on date;
          latest_event_type text;
          latest_effective_on date;
        BEGIN
          -- Match CheckReconciliationEventService and CheckReconciliationStatus.
          -- Match the writer's company-then-source lock order. The source lock
          -- keeps the instrument stable through the state lookup and insert.
          IF num_nonnulls(NEW.payroll_item_id, NEW.non_employee_check_id) <> 1 THEN
            RAISE EXCEPTION 'select exactly one check source' USING ERRCODE = 'check_violation';
          END IF;

          PERFORM 1 FROM companies WHERE id = NEW.company_id FOR NO KEY UPDATE;

          IF NEW.payroll_item_id IS NOT NULL THEN
            SELECT p.pay_period_id, p.check_number, p.net_pay,
                   p.voided IS TRUE OR pp.correction_status IS NOT DISTINCT FROM 'voided'
            INTO source_period_id, source_number, source_amount, source_voided
            FROM payroll_items p
            JOIN pay_periods pp ON pp.id = p.pay_period_id
            WHERE p.id = NEW.payroll_item_id AND p.company_id = NEW.company_id
            FOR NO KEY UPDATE OF p;
          ELSE
            SELECT c.pay_period_id, c.check_number, c.amount, c.voided,
                   c.payment_method, c.paid_at IS NOT NULL, c.payment_date
            INTO source_period_id, source_number, source_amount, source_voided,
                 source_method, source_issued, issued_on
            FROM non_employee_checks c
            WHERE c.id = NEW.non_employee_check_id AND c.company_id = NEW.company_id
            FOR NO KEY UPDATE;
          END IF;

          IF NOT FOUND THEN
            RAISE EXCEPTION 'check source must belong to the company' USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.pay_period_id IS DISTINCT FROM source_period_id THEN
            RAISE EXCEPTION 'pay period must match the check source' USING ERRCODE = 'check_violation';
          END IF;
          IF NOT EXISTS (
            SELECT 1 FROM companies c
            JOIN users u ON u.organization_id = c.organization_id
            WHERE c.id = NEW.company_id AND u.id = NEW.recorded_by_id
          ) THEN
            RAISE EXCEPTION 'recorder must belong to the company organization' USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.non_employee_check_id IS NOT NULL AND source_method <> 'check' THEN
            RAISE EXCEPTION 'only paper checks can be reconciled' USING ERRCODE = 'check_violation';
          END IF;
          IF coalesce(btrim(source_number, blank_space), '') = '' OR NEW.check_number IS DISTINCT FROM source_number THEN
            RAISE EXCEPTION 'check number must match the check source' USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.amount IS DISTINCT FROM source_amount OR NEW.amount = 'NaN'::numeric THEN
            RAISE EXCEPTION 'amount must match the check source' USING ERRCODE = 'check_violation';
          END IF;
          IF coalesce(btrim(NEW.idempotency_key, blank_space), '') = '' OR char_length(NEW.idempotency_key) > 100 THEN
            RAISE EXCEPTION 'idempotency key must contain 1 to 100 characters' USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.effective_on IS NULL OR NOT isfinite(NEW.effective_on) THEN
            RAISE EXCEPTION 'effective date must be finite' USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.effective_on > (clock_timestamp() AT TIME ZONE 'Pacific/Guam')::date THEN
            RAISE EXCEPTION 'effective date cannot be in the future' USING ERRCODE = 'check_violation';
          END IF;

          IF NEW.payroll_item_id IS NOT NULL THEN
            SELECT max(e.effective_on) INTO issued_on
            FROM check_events e
            WHERE e.payroll_item_id = NEW.payroll_item_id
              AND e.check_number = source_number AND e.event_type = 'delivered';
            source_issued := issued_on IS NOT NULL;

            SELECT e.event_type, e.effective_on INTO latest_event_type, latest_effective_on
            FROM check_reconciliation_events e
            WHERE e.payroll_item_id = NEW.payroll_item_id AND e.check_number = source_number
            ORDER BY e.created_at DESC, e.id DESC
            LIMIT 1;
          ELSE
            SELECT e.event_type, e.effective_on INTO latest_event_type, latest_effective_on
            FROM check_reconciliation_events e
            WHERE e.non_employee_check_id = NEW.non_employee_check_id AND e.check_number = source_number
            ORDER BY e.created_at DESC, e.id DESC
            LIMIT 1;
          END IF;

          IF NEW.event_type = 'clearing_reversed' THEN
            IF source_voided OR latest_event_type IS DISTINCT FROM 'cleared' THEN
              RAISE EXCEPTION 'only a cleared check can have clearing reversed' USING ERRCODE = 'check_violation';
            END IF;
            IF NEW.effective_on < latest_effective_on THEN
              RAISE EXCEPTION 'correction date cannot be before the cleared date' USING ERRCODE = 'check_violation';
            END IF;
          ELSIF NEW.event_type IN ('cleared', 'replacement_required') THEN
            -- Match PayrollItem#source_accounting_correction_linked?.
            IF NEW.event_type = 'replacement_required' AND NEW.payroll_item_id IS NOT NULL AND (
              EXISTS (
                SELECT 1 FROM time_tracking_correction_dispositions d
                WHERE d.corrective_payroll_item_id = NEW.payroll_item_id
              ) OR EXISTS (
                SELECT 1 FROM payroll_items p
                JOIN time_tracking_correction_dispositions d ON d.corrective_payroll_item_id = p.id
                WHERE p.correction_for_payroll_item_id = NEW.payroll_item_id
              ) OR EXISTS (
                SELECT 1 FROM time_tracking_entry_allocations a
                JOIN time_tracking_correction_dispositions d ON d.original_allocation_id = a.id
                WHERE a.payroll_item_id = NEW.payroll_item_id
              )
            ) THEN
              RAISE EXCEPTION 'replacement is held for a check with an exact source accounting correction'
                USING ERRCODE = 'check_violation';
            END IF;
            IF source_voided OR NOT source_issued OR latest_event_type IN ('cleared', 'replacement_required') THEN
              IF NEW.event_type = 'cleared' THEN
                RAISE EXCEPTION 'only an issued check can be marked cleared' USING ERRCODE = 'check_violation';
              ELSE
                RAISE EXCEPTION 'only an issued check can require replacement' USING ERRCODE = 'check_violation';
              END IF;
            END IF;
            IF NEW.effective_on < issued_on THEN
              RAISE EXCEPTION 'effective date cannot be before the issue date' USING ERRCODE = 'check_violation';
            END IF;
          END IF;

          IF NEW.event_type = 'cleared' THEN
            -- The existing evidence_type CHECK enforces the allowed values.
            IF NEW.evidence_type IS NULL THEN
              RAISE EXCEPTION 'clearing evidence source is required' USING ERRCODE = 'check_violation';
            END IF;
            IF coalesce(btrim(NEW.evidence_reference, blank_space), '') = '' THEN
              RAISE EXCEPTION 'clearing evidence reference is required' USING ERRCODE = 'check_violation';
            END IF;
          ELSIF NEW.event_type IN ('clearing_reversed', 'replacement_required')
            AND (coalesce(btrim(NEW.reason, blank_space), '') = '' OR char_length(btrim(NEW.reason, ascii_space)) < 10) THEN
            RAISE EXCEPTION 'reason must be at least 10 characters' USING ERRCODE = 'check_violation';
          END IF;
          RETURN NEW;
        END;
        $$ LANGUAGE plpgsql;

        DROP TRIGGER IF EXISTS check_reconciliation_events_validate_insert ON check_reconciliation_events;
        CREATE TRIGGER check_reconciliation_events_validate_insert
        BEFORE INSERT ON check_reconciliation_events
        FOR EACH ROW EXECUTE FUNCTION validate_check_reconciliation_event_insert();
      SQL
    end
  end

  def down
    TenantScope.as_system(reason: "Remove the check reconciliation insert guard") do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "DROP TRIGGER IF EXISTS check_reconciliation_events_validate_insert ON check_reconciliation_events"
      execute "DROP FUNCTION IF EXISTS validate_check_reconciliation_event_insert()"
    end
  end
end
