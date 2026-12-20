-- Current database guards omitted by Rails Ruby schema dumps.
-- Definitions retain migration order so later function replacements win.
-- Install transactionally after schema load; ordinary migrations remain authoritative for upgrades.

-- 20260717120000_protect_platform_owner_and_enrich_audit_history.rb
CREATE OR REPLACE FUNCTION prevent_primary_platform_owner_delete()
RETURNS trigger AS $$
BEGIN
  IF OLD.platform_owner = TRUE THEN
    RAISE EXCEPTION 'The primary platform owner cannot be deleted';
  END IF;
  RETURN OLD;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS protect_primary_platform_owner_delete ON users;
CREATE TRIGGER protect_primary_platform_owner_delete
BEFORE DELETE ON users
FOR EACH ROW
EXECUTE FUNCTION prevent_primary_platform_owner_delete();

-- 20260908120000_create_payroll_go_live_reviews.rb
CREATE OR REPLACE FUNCTION prevent_pay_period_parallel_run_clear()
RETURNS trigger AS $$
BEGIN
  IF OLD.parallel_run = TRUE AND NEW.parallel_run = FALSE THEN
    RAISE EXCEPTION 'parallel_run cannot be cleared after a payroll is used for comparison'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS pay_periods_parallel_run_immutable ON pay_periods;
CREATE TRIGGER pay_periods_parallel_run_immutable
BEFORE UPDATE OF parallel_run ON pay_periods
FOR EACH ROW
EXECUTE FUNCTION prevent_pay_period_parallel_run_clear();

-- 20260913080000_create_employee_document_requirements.rb
CREATE OR REPLACE FUNCTION prevent_employee_document_requirement_event_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $function$
BEGIN
  RAISE EXCEPTION 'employee_document_requirement_events are append-only'
    USING ERRCODE = 'integrity_constraint_violation';
END;
$function$;

DROP TRIGGER IF EXISTS employee_document_requirement_events_append_only ON employee_document_requirement_events;
CREATE TRIGGER employee_document_requirement_events_append_only
BEFORE UPDATE OR DELETE ON employee_document_requirement_events
FOR EACH ROW
EXECUTE FUNCTION prevent_employee_document_requirement_event_mutation();

-- 20260914040000_create_check_reconciliation_events.rb
CREATE OR REPLACE FUNCTION prevent_check_evidence_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION '% records are append-only', TG_TABLE_NAME;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS check_events_append_only ON check_events;
CREATE TRIGGER check_events_append_only
BEFORE UPDATE OR DELETE ON check_events
FOR EACH ROW EXECUTE FUNCTION prevent_check_evidence_mutation();

DROP TRIGGER IF EXISTS check_reconciliation_events_append_only ON check_reconciliation_events;
CREATE TRIGGER check_reconciliation_events_append_only
BEFORE UPDATE OR DELETE ON check_reconciliation_events
FOR EACH ROW EXECUTE FUNCTION prevent_check_evidence_mutation();

-- 20260914050000_create_payroll_filing_records.rb
CREATE OR REPLACE FUNCTION prevent_payroll_filing_event_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'payroll_filing_events are append-only';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS payroll_filing_events_append_only ON payroll_filing_events;
CREATE TRIGGER payroll_filing_events_append_only
BEFORE UPDATE OR DELETE ON payroll_filing_events
FOR EACH ROW EXECUTE FUNCTION prevent_payroll_filing_event_mutation();

-- 20260914060000_add_certification_evidence_to_employee_reviews.rb
CREATE OR REPLACE FUNCTION prevent_employee_configuration_review_resolution_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'employee_configuration_review_resolutions are append-only';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_configuration_review_resolutions_append_only ON employee_configuration_review_resolutions;
CREATE TRIGGER employee_configuration_review_resolutions_append_only
BEFORE UPDATE OR DELETE ON employee_configuration_review_resolutions
FOR EACH ROW EXECUTE FUNCTION prevent_employee_configuration_review_resolution_mutation();

-- 20260928010000_create_payroll_item_legacy_dispositions.rb
CREATE OR REPLACE FUNCTION prevent_payroll_item_legacy_disposition_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'payroll_item_legacy_dispositions are append-only';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS payroll_item_legacy_dispositions_append_only ON payroll_item_legacy_dispositions;
CREATE TRIGGER payroll_item_legacy_dispositions_append_only
BEFORE UPDATE OR DELETE ON payroll_item_legacy_dispositions
FOR EACH ROW EXECUTE FUNCTION prevent_payroll_item_legacy_disposition_mutation();

-- 20261003020100_create_direct_deposit_payment_confirmations.rb
CREATE OR REPLACE FUNCTION prevent_check_evidence_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION '% records are append-only', TG_TABLE_NAME;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS direct_deposit_payment_confirmations_append_only ON direct_deposit_payment_confirmations;
CREATE TRIGGER direct_deposit_payment_confirmations_append_only
BEFORE UPDATE OR DELETE ON direct_deposit_payment_confirmations
FOR EACH ROW EXECUTE FUNCTION prevent_check_evidence_mutation();

-- 20261003020200_create_non_employee_check_supersessions.rb
CREATE OR REPLACE FUNCTION protect_non_employee_check_supersession() RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'Non-employee check supersession evidence is append-only';
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS protect_non_employee_check_supersessions ON non_employee_check_supersessions;
CREATE TRIGGER protect_non_employee_check_supersessions
  BEFORE UPDATE OR DELETE ON non_employee_check_supersessions
  FOR EACH ROW EXECUTE FUNCTION protect_non_employee_check_supersession();

-- 20261003020300_harden_non_employee_check_supersessions.rb
CREATE OR REPLACE FUNCTION validate_non_employee_check_supersession_tenant() RETURNS trigger AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM non_employee_checks c
    JOIN payroll_items p ON p.id = NEW.payroll_item_id
    JOIN companies co ON co.id = c.company_id
    JOIN users u ON u.id = NEW.user_id
    WHERE c.id = NEW.non_employee_check_id
      AND c.company_id = NEW.company_id
      AND p.company_id = NEW.company_id
      AND u.organization_id = co.organization_id
  ) THEN
    RAISE EXCEPTION 'Supersession records must belong to the same company and reviewer organization';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS validate_non_employee_check_supersession_tenant_on_insert ON non_employee_check_supersessions;
CREATE TRIGGER validate_non_employee_check_supersession_tenant_on_insert
  BEFORE INSERT ON non_employee_check_supersessions
  FOR EACH ROW EXECUTE FUNCTION validate_non_employee_check_supersession_tenant();

-- 20261003020400_validate_non_employee_check_supersession_facts.rb
CREATE OR REPLACE FUNCTION validate_non_employee_check_supersession_tenant() RETURNS trigger AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM non_employee_checks c
    JOIN payroll_items p ON p.id = NEW.payroll_item_id
    JOIN pay_periods pp ON pp.id = p.pay_period_id
    JOIN employees e ON e.id = p.employee_id
    JOIN companies co ON co.id = c.company_id
    JOIN users u ON u.id = NEW.user_id
    JOIN check_events d ON d.id = (NEW.verified_facts->>'delivery_event_id')::bigint
    WHERE c.id = NEW.non_employee_check_id
      AND c.company_id = NEW.company_id
      AND p.company_id = NEW.company_id
      AND pp.company_id = NEW.company_id
      AND e.company_id = NEW.company_id
      AND u.organization_id = co.organization_id
      AND c.pay_period_id IS NULL AND c.voided = false
      AND c.printed_at IS NOT NULL AND c.paid_at IS NULL
      AND c.payment_method = 'check'
      AND NOT EXISTS (SELECT 1 FROM payroll_liability_check_allocations a WHERE a.non_employee_check_id = c.id)
      AND pp.status = 'committed' AND p.voided = false
      AND (p.payment_delivery_method IS NULL OR p.payment_delivery_method = 'paper_check')
      AND d.payroll_item_id = p.id AND d.event_type = 'delivered'
      AND d.check_number = p.check_number
      AND c.check_number ~ '^[0-9]+$' AND p.check_number ~ '^[0-9]+$'
      AND coalesce(nullif(ltrim(c.check_number, '0'), ''), '0') = coalesce(nullif(ltrim(p.check_number, '0'), ''), '0')
      AND c.amount = p.net_pay
      AND NEW.verified_facts->'recipient_verified' = 'true'::jsonb
      AND NEW.verified_facts->>'standalone_payee' = c.payable_to
      AND NEW.verified_facts->>'payroll_employee_id' = p.employee_id::text
      AND NEW.verified_facts->>'payroll_employee_name' = concat_ws(' ', nullif(btrim(e.first_name), ''), nullif(btrim(e.middle_name), ''), nullif(btrim(e.last_name), ''))
      AND NEW.verified_facts->>'standalone_check_number' = c.check_number
      AND NEW.verified_facts->>'payroll_check_number' = p.check_number
      AND NEW.verified_facts->>'normalized_check_number' = coalesce(nullif(ltrim(p.check_number, '0'), ''), '0')
      AND (NEW.verified_facts->>'standalone_amount')::numeric = c.amount
      AND (NEW.verified_facts->>'payroll_net_amount')::numeric = p.net_pay
      AND NEW.verified_facts->>'delivered_on' = d.effective_on::text
      AND NEW.verified_facts->>'delivery_evidence_type' IS NOT DISTINCT FROM d.evidence_type
      AND NEW.verified_facts->>'delivery_evidence_reference' IS NOT DISTINCT FROM d.evidence_reference
  ) THEN
    RAISE EXCEPTION 'Supersession requires matching company, check, amount, recipient attestation, and delivery evidence';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 20261003020500_create_check_supersession_rollout_approvals.rb (updated by 20261127150000_harden_demo_flag_db_guards.rb)
CREATE OR REPLACE FUNCTION protect_check_supersession_rollout_approval() RETURNS trigger AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN
    RAISE EXCEPTION 'Check supersession rollout approvals are append-only';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM companies c JOIN users u ON u.id = NEW.approved_by_id
    WHERE c.id = NEW.company_id AND c.payroll_environment = 'live' AND NOT c.demo
      AND u.organization_id = c.organization_id AND u.active = true
      AND u.role IN (5, 6)
  ) OR length(btrim(NEW.reason)) < 20 THEN
    RAISE EXCEPTION 'Live-check rollout approval requires an active organization administrator and documented reason';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS protect_check_supersession_rollout_approvals ON check_supersession_rollout_approvals;
CREATE TRIGGER protect_check_supersession_rollout_approvals
  BEFORE INSERT OR UPDATE OR DELETE ON check_supersession_rollout_approvals
  FOR EACH ROW EXECUTE FUNCTION protect_check_supersession_rollout_approval();

-- 20261003020600_enforce_check_supersession_rollout_approval.rb (updated by 20261127150000_harden_demo_flag_db_guards.rb)
CREATE OR REPLACE FUNCTION enforce_check_supersession_rollout_approval() RETURNS trigger AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM companies c JOIN users u ON u.id = NEW.user_id
    WHERE c.id = NEW.company_id AND u.organization_id = c.organization_id
      AND u.active = true AND u.role IN (5, 6, 0, 1)
  ) THEN
    RAISE EXCEPTION 'Check supersession requires an active manager or administrator';
  END IF;
  IF EXISTS (SELECT 1 FROM companies WHERE id = NEW.company_id AND payroll_environment = 'live' AND NOT demo)
    AND NOT EXISTS (SELECT 1 FROM check_supersession_rollout_approvals WHERE company_id = NEW.company_id) THEN
    RAISE EXCEPTION 'Live-check supersession requires company-specific rollout approval';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS enforce_check_supersession_rollout_approval_on_insert ON non_employee_check_supersessions;
CREATE TRIGGER enforce_check_supersession_rollout_approval_on_insert
  BEFORE INSERT ON non_employee_check_supersessions
  FOR EACH ROW EXECUTE FUNCTION enforce_check_supersession_rollout_approval();

-- 20261003020700_prevent_voiding_superseded_payroll_items.rb
CREATE OR REPLACE FUNCTION prevent_voiding_superseded_payroll_item() RETURNS trigger AS $$
BEGIN
  IF NEW.voided = true AND OLD.voided = false
    AND EXISTS (SELECT 1 FROM non_employee_check_supersessions WHERE payroll_item_id = OLD.id) THEN
    RAISE EXCEPTION 'A payroll check linked to a duplicate software record cannot be voided';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS prevent_voiding_superseded_payroll_item_on_update ON payroll_items;
CREATE TRIGGER prevent_voiding_superseded_payroll_item_on_update
  BEFORE UPDATE OF voided ON payroll_items
  FOR EACH ROW EXECUTE FUNCTION prevent_voiding_superseded_payroll_item();

-- 20261003020800_prevent_voiding_periods_with_superseded_checks.rb
CREATE OR REPLACE FUNCTION prevent_voiding_period_with_superseded_checks() RETURNS trigger AS $$
BEGIN
  IF NEW.correction_status = 'voided' AND OLD.correction_status IS DISTINCT FROM 'voided'
    AND EXISTS (
      SELECT 1 FROM payroll_items p
      JOIN non_employee_check_supersessions s ON s.payroll_item_id = p.id
      WHERE p.pay_period_id = OLD.id
    ) THEN
    RAISE EXCEPTION 'A pay period with a payroll check linked to a duplicate software record cannot be voided';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS prevent_voiding_period_with_superseded_checks_on_update ON pay_periods;
CREATE TRIGGER prevent_voiding_period_with_superseded_checks_on_update
  BEFORE UPDATE OF correction_status ON pay_periods
  FOR EACH ROW EXECUTE FUNCTION prevent_voiding_period_with_superseded_checks();

-- 20261003020900_protect_superseded_payroll_item_facts.rb
CREATE OR REPLACE FUNCTION protect_superseded_payroll_item_facts() RETURNS trigger AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM non_employee_check_supersessions WHERE payroll_item_id = OLD.id)
    AND (
      NEW.check_number IS DISTINCT FROM OLD.check_number OR
      NEW.net_pay IS DISTINCT FROM OLD.net_pay OR
      NEW.employee_id IS DISTINCT FROM OLD.employee_id OR
      NEW.pay_period_id IS DISTINCT FROM OLD.pay_period_id OR
      NEW.company_id IS DISTINCT FROM OLD.company_id OR
      NEW.payment_delivery_method IS DISTINCT FROM OLD.payment_delivery_method
    ) THEN
    RAISE EXCEPTION 'A payroll check linked to a duplicate software record cannot change verified payment facts';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS protect_superseded_payroll_item_facts_on_update ON payroll_items;
CREATE TRIGGER protect_superseded_payroll_item_facts_on_update
  BEFORE UPDATE OF check_number, net_pay, employee_id, pay_period_id, company_id, payment_delivery_method ON payroll_items
  FOR EACH ROW EXECUTE FUNCTION protect_superseded_payroll_item_facts();

-- 20261003021300_create_time_tracking_legacy_identity_bindings.rb
CREATE OR REPLACE FUNCTION protect_legacy_identity_binding() RETURNS trigger AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN
    RAISE EXCEPTION 'Legacy identity bindings are append-only';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM time_tracking_entry_allocations a
    JOIN time_tracking_imports i ON i.id = a.time_tracking_import_id
    JOIN time_tracking_sources s ON s.id = a.time_tracking_source_id
    JOIN payroll_items p ON p.id = a.payroll_item_id
    JOIN employees e ON e.id = a.employee_id
    JOIN pay_periods pp ON pp.id = a.pay_period_id
    JOIN companies c ON c.id = a.company_id
    JOIN users u ON u.id = NEW.approved_by_id
    JOIN time_tracking_employee_mappings m ON m.id = NEW.time_tracking_employee_mapping_id
    WHERE a.id = NEW.time_tracking_entry_allocation_id AND a.source_user_uuid IS NULL
      AND a.company_id = NEW.company_id AND s.company_id = c.id AND p.company_id = c.id
      AND e.company_id = c.id AND pp.company_id = c.id AND p.employee_id = e.id
      AND p.pay_period_id = pp.id AND i.pay_period_id = pp.id AND i.time_tracking_source_id = s.id
      AND a.time_tracking_source_id = NEW.time_tracking_source_id AND a.employee_id = NEW.employee_id
      AND a.source_user_id = NEW.source_user_id AND a.source_time_entry_id = NEW.source_time_entry_id
      AND a.line_key = NEW.source_line_key AND a.original_work_date = NEW.original_work_date
      AND i.external_batch_id = NEW.external_batch_id AND i.external_batch_checksum = NEW.batch_checksum
      AND s.expected_source_instance_id::text = NEW.source_instance_id::text
      AND m.company_id = c.id AND m.time_tracking_source_id = s.id AND m.employee_id = e.id
      AND m.source_user_id = a.source_user_id AND (m.source_user_uuid IS NULL OR m.source_user_uuid::text = NEW.source_user_uuid::text)
      AND u.organization_id = c.organization_id AND u.active = true AND u.role IN (0,1,5,6)
  ) THEN
    RAISE EXCEPTION 'Legacy identity binding tenant, source, owner, or batch evidence changed';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS legacy_identity_binding_integrity ON time_tracking_legacy_identity_bindings;
CREATE TRIGGER legacy_identity_binding_integrity
BEFORE INSERT OR UPDATE OR DELETE ON time_tracking_legacy_identity_bindings
FOR EACH ROW EXECUTE FUNCTION protect_legacy_identity_binding();

CREATE OR REPLACE FUNCTION protect_bound_legacy_allocation() RETURNS trigger AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM time_tracking_legacy_identity_bindings WHERE time_tracking_entry_allocation_id = OLD.id) THEN
    RAISE EXCEPTION 'An allocation with approved legacy identity evidence is immutable';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS bound_legacy_allocation_immutable ON time_tracking_entry_allocations;
CREATE TRIGGER bound_legacy_allocation_immutable
BEFORE UPDATE OR DELETE ON time_tracking_entry_allocations
FOR EACH ROW EXECUTE FUNCTION protect_bound_legacy_allocation();

-- 20261003021400_gate_existing_sources_on_approved_history.rb
CREATE OR REPLACE FUNCTION protect_verified_history_receipt() RETURNS trigger AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN RAISE EXCEPTION 'Verified history receipts are append-only'; END IF;
  IF NEW.coverage_verified AND (
    NEW.accepted_manifest_sha256 IS DISTINCT FROM NEW.manifest_sha256 OR
    NEW.source_instance_id IS NULL OR NEW.release_owner IS NULL OR length(btrim(NEW.release_owner)) = 0 OR
    NOT EXISTS (SELECT 1 FROM time_tracking_sources s JOIN companies c ON c.id = s.company_id
      JOIN users u ON u.id = NEW.approved_by_id WHERE s.id = NEW.time_tracking_source_id
      AND s.company_id = NEW.company_id AND s.expected_source_instance_id::text = NEW.source_instance_id::text
      AND u.organization_id = c.organization_id AND u.active = true AND u.role IN (0,1,5,6))
  ) THEN RAISE EXCEPTION 'Verified history receipt requires accepted installation-bound owner approval'; END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS verified_history_receipt_integrity ON aire_verified_history_rollout_receipts;
CREATE TRIGGER verified_history_receipt_integrity BEFORE INSERT OR UPDATE OR DELETE
ON aire_verified_history_rollout_receipts FOR EACH ROW EXECUTE FUNCTION protect_verified_history_receipt();

-- 20261003040000_scope_historical_reconciliation_approvers.rb
CREATE OR REPLACE FUNCTION historical_time_reconciliation_actor_allowed(actor_id bigint, target_company_id bigint)
RETURNS boolean AS $$
  SELECT EXISTS (
    SELECT 1 FROM users u JOIN companies c ON c.id = target_company_id
    JOIN organizations o ON o.id = c.organization_id
    WHERE u.id = actor_id AND u.active = true AND c.active = true
      AND c.test_workspace_archived_at IS NULL AND o.status = 'active'
      AND (u.role = 5 OR (u.organization_id = c.organization_id AND (
        u.role IN (0,6) OR (u.role IN (1,3) AND (
          EXISTS (SELECT 1 FROM company_assignments ca WHERE ca.user_id = u.id AND ca.company_id = c.id
            AND (ca.expires_at IS NULL OR ca.expires_at > CURRENT_TIMESTAMP))
          OR (u.company_id = c.id AND NOT EXISTS (
            SELECT 1 FROM company_assignments ca JOIN companies assigned ON assigned.id = ca.company_id
            WHERE ca.user_id = u.id AND assigned.organization_id = u.organization_id
              AND assigned.test_workspace_archived_at IS NULL
              AND (ca.expires_at IS NULL OR ca.expires_at > CURRENT_TIMESTAMP)
          ))
        ))
      )))
  );
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION protect_legacy_identity_binding() RETURNS trigger AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN
    RAISE EXCEPTION 'Legacy identity bindings are append-only';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM time_tracking_entry_allocations a
    JOIN time_tracking_imports i ON i.id = a.time_tracking_import_id
    JOIN time_tracking_sources s ON s.id = a.time_tracking_source_id
    JOIN payroll_items p ON p.id = a.payroll_item_id
    JOIN employees e ON e.id = a.employee_id
    JOIN pay_periods pp ON pp.id = a.pay_period_id
    JOIN companies c ON c.id = a.company_id
    JOIN users u ON u.id = NEW.approved_by_id
    JOIN time_tracking_employee_mappings m ON m.id = NEW.time_tracking_employee_mapping_id
    WHERE a.id = NEW.time_tracking_entry_allocation_id AND a.source_user_uuid IS NULL
      AND a.company_id = NEW.company_id AND s.company_id = c.id AND p.company_id = c.id
      AND e.company_id = c.id AND pp.company_id = c.id AND p.employee_id = e.id
      AND p.pay_period_id = pp.id AND i.pay_period_id = pp.id AND i.time_tracking_source_id = s.id
      AND a.time_tracking_source_id = NEW.time_tracking_source_id AND a.employee_id = NEW.employee_id
      AND a.source_user_id = NEW.source_user_id AND a.source_time_entry_id = NEW.source_time_entry_id
      AND a.line_key = NEW.source_line_key AND a.original_work_date = NEW.original_work_date
      AND i.external_batch_id = NEW.external_batch_id AND i.external_batch_checksum = NEW.batch_checksum
      AND s.expected_source_instance_id::text = NEW.source_instance_id::text
      AND m.company_id = c.id AND m.time_tracking_source_id = s.id AND m.employee_id = e.id
      AND m.source_user_id = a.source_user_id AND (m.source_user_uuid IS NULL OR m.source_user_uuid::text = NEW.source_user_uuid::text)
      AND historical_time_reconciliation_actor_allowed(u.id, c.id)
  ) THEN
    RAISE EXCEPTION 'Legacy identity binding tenant, source, owner, or batch evidence changed';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION protect_verified_history_receipt() RETURNS trigger AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN RAISE EXCEPTION 'Verified history receipts are append-only'; END IF;
  IF NEW.coverage_verified AND (
    NEW.accepted_manifest_sha256 IS DISTINCT FROM NEW.manifest_sha256 OR
    NEW.source_instance_id IS NULL OR NEW.release_owner IS NULL OR length(btrim(NEW.release_owner)) = 0 OR
    NOT EXISTS (SELECT 1 FROM time_tracking_sources s JOIN companies c ON c.id = s.company_id
      JOIN users u ON u.id = NEW.approved_by_id WHERE s.id = NEW.time_tracking_source_id
      AND s.company_id = NEW.company_id AND s.expected_source_instance_id::text = NEW.source_instance_id::text
      AND historical_time_reconciliation_actor_allowed(u.id, c.id))
  ) THEN RAISE EXCEPTION 'Verified history receipt requires accepted installation-bound owner approval'; END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 20261003050000_preserve_supersession_employee_name_format.rb
CREATE OR REPLACE FUNCTION validate_non_employee_check_supersession_tenant() RETURNS trigger AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM non_employee_checks c
    JOIN payroll_items p ON p.id = NEW.payroll_item_id
    JOIN pay_periods pp ON pp.id = p.pay_period_id
    JOIN employees e ON e.id = p.employee_id
    JOIN companies co ON co.id = c.company_id
    JOIN users u ON u.id = NEW.user_id
    JOIN check_events d ON d.id = (NEW.verified_facts->>'delivery_event_id')::bigint
    WHERE c.id = NEW.non_employee_check_id
      AND c.company_id = NEW.company_id
      AND p.company_id = NEW.company_id
      AND pp.company_id = NEW.company_id
      AND e.company_id = NEW.company_id
      AND u.organization_id = co.organization_id
      AND c.pay_period_id IS NULL AND c.voided = false
      AND c.printed_at IS NOT NULL AND c.paid_at IS NULL
      AND c.payment_method = 'check'
      AND NOT EXISTS (SELECT 1 FROM payroll_liability_check_allocations a WHERE a.non_employee_check_id = c.id)
      AND pp.status = 'committed' AND p.voided = false
      AND (p.payment_delivery_method IS NULL OR p.payment_delivery_method = 'paper_check')
      AND d.payroll_item_id = p.id AND d.event_type = 'delivered'
      AND d.check_number = p.check_number
      AND c.check_number ~ '^[0-9]+$' AND p.check_number ~ '^[0-9]+$'
      AND coalesce(nullif(ltrim(c.check_number, '0'), ''), '0') = coalesce(nullif(ltrim(p.check_number, '0'), ''), '0')
      AND c.amount = p.net_pay
      AND NEW.verified_facts->'recipient_verified' = 'true'::jsonb
      AND NEW.verified_facts->>'standalone_payee' = c.payable_to
      AND NEW.verified_facts->>'payroll_employee_id' = p.employee_id::text
      AND NEW.verified_facts->>'payroll_employee_name' = concat_ws(' ', CASE WHEN e.first_name !~ '^[[:space:]]*$' THEN e.first_name END, CASE WHEN e.middle_name !~ '^[[:space:]]*$' THEN e.middle_name END, CASE WHEN e.last_name !~ '^[[:space:]]*$' THEN e.last_name END)
      AND NEW.verified_facts->>'standalone_check_number' = c.check_number
      AND NEW.verified_facts->>'payroll_check_number' = p.check_number
      AND NEW.verified_facts->>'normalized_check_number' = coalesce(nullif(ltrim(p.check_number, '0'), ''), '0')
      AND (NEW.verified_facts->>'standalone_amount')::numeric = c.amount
      AND (NEW.verified_facts->>'payroll_net_amount')::numeric = p.net_pay
      AND NEW.verified_facts->>'delivered_on' = d.effective_on::text
      AND NEW.verified_facts->>'delivery_evidence_type' IS NOT DISTINCT FROM d.evidence_type
      AND NEW.verified_facts->>'delivery_evidence_reference' IS NOT DISTINCT FROM d.evidence_reference
  ) THEN
    RAISE EXCEPTION 'Supersession requires matching company, check, amount, recipient attestation, and delivery evidence';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 20261006090000_complete_retirement_compliance_inputs.rb
CREATE OR REPLACE FUNCTION prevent_retirement_year_input_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'employee_retirement_year_inputs are append-only';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS retirement_year_inputs_append_only ON employee_retirement_year_inputs;
CREATE TRIGGER retirement_year_inputs_append_only
BEFORE UPDATE OR DELETE ON employee_retirement_year_inputs
FOR EACH ROW EXECUTE FUNCTION prevent_retirement_year_input_mutation();

-- 20261009070000_create_time_tracking_correction_dispositions.rb
CREATE OR REPLACE FUNCTION prevent_time_tracking_correction_evidence_mutation() RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'Exact source accounting correction evidence is append-only';
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS immutable_time_tracking_correction_dispositions ON time_tracking_correction_dispositions;
CREATE TRIGGER immutable_time_tracking_correction_dispositions
  BEFORE UPDATE OR DELETE ON time_tracking_correction_dispositions
  FOR EACH ROW EXECUTE FUNCTION prevent_time_tracking_correction_evidence_mutation();
CREATE OR REPLACE FUNCTION protect_time_tracking_correction_receipt_evidence() RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'DELETE' OR NEW.payload IS DISTINCT FROM OLD.payload OR
    NEW.event_id IS DISTINCT FROM OLD.event_id OR
    NEW.time_tracking_correction_disposition_id IS DISTINCT FROM OLD.time_tracking_correction_disposition_id THEN
    RAISE EXCEPTION 'Exact source accounting receipt evidence is immutable';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS immutable_time_tracking_correction_receipts ON time_tracking_correction_receipts;
CREATE TRIGGER immutable_time_tracking_correction_receipts
  BEFORE UPDATE OR DELETE ON time_tracking_correction_receipts
  FOR EACH ROW EXECUTE FUNCTION protect_time_tracking_correction_receipt_evidence();

-- 20261011050000_add_financial_correction_source_lineage.rb
CREATE OR REPLACE FUNCTION protect_financial_correction_source_evidence() RETURNS trigger AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Financial correction Source evidence is append-only';
  END IF;
  IF (to_jsonb(NEW) - ARRAY['accepted_receipt','accepted_at','updated_at']) IS DISTINCT FROM
     (to_jsonb(OLD) - ARRAY['accepted_receipt','accepted_at','updated_at']) OR
     (OLD.accepted_receipt <> '{}'::jsonb AND (NEW.accepted_receipt IS DISTINCT FROM OLD.accepted_receipt OR NEW.accepted_at IS DISTINCT FROM OLD.accepted_at)) THEN
    RAISE EXCEPTION 'Financial correction Source evidence is immutable';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS immutable_financial_correction_source_links ON time_tracking_financial_correction_links;
CREATE TRIGGER immutable_financial_correction_source_links BEFORE UPDATE OR DELETE ON time_tracking_financial_correction_links
  FOR EACH ROW EXECUTE FUNCTION protect_financial_correction_source_evidence();
DROP TRIGGER IF EXISTS immutable_financial_correction_source_links_truncate ON time_tracking_financial_correction_links;
CREATE TRIGGER immutable_financial_correction_source_links_truncate BEFORE TRUNCATE ON time_tracking_financial_correction_links
  FOR EACH STATEMENT EXECUTE FUNCTION protect_financial_correction_source_evidence();
CREATE OR REPLACE FUNCTION protect_financial_correction_origin_and_outbox() RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    IF EXISTS (SELECT 1 FROM aire_payroll_entry_acknowledgements WHERE financial_correction_link_id IS NOT NULL) THEN
      RAISE EXCEPTION 'Financial correction outbox is append-only';
    END IF;
    RETURN NULL;
  END IF;
  IF TG_OP = 'DELETE' THEN
    IF OLD.financial_correction_link_id IS NOT NULL THEN
      RAISE EXCEPTION 'Financial correction outbox is append-only';
    END IF;
    RETURN OLD;
  END IF;
  IF TG_TABLE_NAME = 'payroll_items' THEN
    IF OLD.financial_correction_origin_item_id IS NOT NULL AND NEW.financial_correction_origin_item_id IS DISTINCT FROM OLD.financial_correction_origin_item_id THEN
      RAISE EXCEPTION 'Financial correction origin is immutable';
    END IF;
  ELSE
    IF NEW.financial_correction_link_id IS DISTINCT FROM OLD.financial_correction_link_id OR NEW.wire_payload IS DISTINCT FROM OLD.wire_payload OR
       (OLD.financial_correction_link_id IS NOT NULL AND
        (to_jsonb(NEW) - ARRAY['delivered_at','enqueued_at','last_error','updated_at']) IS DISTINCT FROM
        (to_jsonb(OLD) - ARRAY['delivered_at','enqueued_at','last_error','updated_at'])) THEN
      RAISE EXCEPTION 'Financial correction outbox payload is immutable';
    END IF;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS immutable_financial_correction_origin ON payroll_items;
CREATE TRIGGER immutable_financial_correction_origin BEFORE UPDATE ON payroll_items
  FOR EACH ROW EXECUTE FUNCTION protect_financial_correction_origin_and_outbox();
DROP TRIGGER IF EXISTS immutable_financial_correction_outbox ON aire_payroll_entry_acknowledgements;
CREATE TRIGGER immutable_financial_correction_outbox BEFORE UPDATE OR DELETE ON aire_payroll_entry_acknowledgements
  FOR EACH ROW EXECUTE FUNCTION protect_financial_correction_origin_and_outbox();
DROP TRIGGER IF EXISTS immutable_financial_correction_outbox_truncate ON aire_payroll_entry_acknowledgements;
CREATE TRIGGER immutable_financial_correction_outbox_truncate BEFORE TRUNCATE ON aire_payroll_entry_acknowledgements
  FOR EACH STATEMENT EXECUTE FUNCTION protect_financial_correction_origin_and_outbox();

-- 20261014020000_capture_time_tracking_allocation_earnings.rb
CREATE OR REPLACE FUNCTION protect_source_earning_capture() RETURNS trigger AS $$
BEGIN
  IF OLD.earning_snapshot <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Captured source earning allocations are append-only';
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.earning_snapshot IS DISTINCT FROM OLD.earning_snapshot THEN
    RAISE EXCEPTION 'Historical source earning captures cannot be invented';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS source_earning_capture_immutable ON time_tracking_entry_allocations;
CREATE TRIGGER source_earning_capture_immutable BEFORE UPDATE OR DELETE ON time_tracking_entry_allocations
  FOR EACH ROW EXECUTE FUNCTION protect_source_earning_capture();

-- 20261024100000_create_payroll_item_fica_basis_proofs.rb
CREATE OR REPLACE FUNCTION prevent_fica_basis_proof_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'payroll_item_fica_basis_proofs are append-only';
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS fica_basis_proofs_append_only ON payroll_item_fica_basis_proofs;
CREATE TRIGGER fica_basis_proofs_append_only
BEFORE UPDATE OR DELETE ON payroll_item_fica_basis_proofs
FOR EACH ROW EXECUTE FUNCTION prevent_fica_basis_proof_mutation();
DROP TRIGGER IF EXISTS fica_basis_proofs_no_truncate ON payroll_item_fica_basis_proofs;
CREATE TRIGGER fica_basis_proofs_no_truncate BEFORE TRUNCATE ON payroll_item_fica_basis_proofs
FOR EACH STATEMENT EXECUTE FUNCTION prevent_fica_basis_proof_mutation();

-- Audited, configure-once automatic-lock rollout boundary.
CREATE OR REPLACE FUNCTION protect_time_tracking_lock_rollout() RETURNS trigger AS $$
BEGIN
  IF NEW.cutoff_enforcement_starts_on IS DISTINCT FROM OLD.cutoff_enforcement_starts_on THEN
    RAISE EXCEPTION 'the configured payroll lock rollout boundary is immutable';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS time_tracking_lock_rollout_immutable ON time_tracking_sources;
CREATE TRIGGER time_tracking_lock_rollout_immutable BEFORE UPDATE ON time_tracking_sources
FOR EACH ROW EXECUTE FUNCTION protect_time_tracking_lock_rollout();

CREATE OR REPLACE FUNCTION audit_time_tracking_lock_rollout() RETURNS trigger AS $$
BEGIN
  IF NEW.source_type = 'aire_services' THEN
    INSERT INTO audit_logs (action, actor_name, actor_role, actor_type, company_id, organization_id,
      record_type, record_id, event_category, metadata, created_at)
    SELECT 'time_tracking_source#lock_rollout_configured', 'Approved lock rollout', 'system', 'system_job',
      NEW.company_id, companies.organization_id, 'TimeTrackingSource', NEW.id, 'integration',
      jsonb_build_object('cutoff_enforcement_starts_on', NEW.cutoff_enforcement_starts_on,
        'reason', 'Approved rollout: periods before October 16, 2026 lock only on explicit operator request'),
      CURRENT_TIMESTAMP
    FROM companies WHERE companies.id = NEW.company_id;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS time_tracking_lock_rollout_audit ON time_tracking_sources;
CREATE TRIGGER time_tracking_lock_rollout_audit AFTER INSERT ON time_tracking_sources
FOR EACH ROW EXECUTE FUNCTION audit_time_tracking_lock_rollout();

-- 20261031100000_protect_employee_year_fica_source_reviews.rb
CREATE OR REPLACE FUNCTION prevent_fica_source_review_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'employee_year_fica_source_reviews are append-only';
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS fica_source_reviews_append_only ON employee_year_fica_source_reviews;
CREATE TRIGGER fica_source_reviews_append_only
BEFORE UPDATE OR DELETE ON employee_year_fica_source_reviews
FOR EACH ROW EXECUTE FUNCTION prevent_fica_source_review_mutation();
DROP TRIGGER IF EXISTS fica_source_reviews_no_truncate ON employee_year_fica_source_reviews;
CREATE TRIGGER fica_source_reviews_no_truncate BEFORE TRUNCATE ON employee_year_fica_source_reviews
FOR EACH STATEMENT EXECUTE FUNCTION prevent_fica_source_review_mutation();

-- 20261101090000_create_historical_paycheck_fica_basis_proofs.rb
CREATE OR REPLACE FUNCTION prevent_imported_fica_proof_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'historical_paycheck_fica_basis_proofs are append-only';
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS imported_fica_proofs_append_only ON historical_paycheck_fica_basis_proofs;
CREATE TRIGGER imported_fica_proofs_append_only
BEFORE UPDATE OR DELETE ON historical_paycheck_fica_basis_proofs
FOR EACH ROW EXECUTE FUNCTION prevent_imported_fica_proof_mutation();
DROP TRIGGER IF EXISTS imported_fica_proofs_no_truncate ON historical_paycheck_fica_basis_proofs;
CREATE TRIGGER imported_fica_proofs_no_truncate BEFORE TRUNCATE ON historical_paycheck_fica_basis_proofs
FOR EACH STATEMENT EXECUTE FUNCTION prevent_imported_fica_proof_mutation();

CREATE OR REPLACE FUNCTION retain_published_payroll_reviews()
RETURNS trigger AS $$
BEGIN
  IF OLD.client_payroll_approval_required OR NEW.client_payroll_approval_required THEN
    UPDATE payroll_review_packages AS review
    SET sent_for_client_approval_at = COALESCE(review.sent_for_client_approval_at, CURRENT_TIMESTAMP),
        client_review_history_unknown = FALSE
    FROM pay_periods
    WHERE review.company_id = NEW.id
      AND review.pay_period_id = pay_periods.id
      AND review.superseded_at IS NULL
      AND pay_periods.status IN ('calculated', 'approved');
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS companies_retain_published_payroll_reviews ON companies;
CREATE TRIGGER companies_retain_published_payroll_reviews
BEFORE UPDATE OF client_payroll_approval_required ON companies
FOR EACH ROW
EXECUTE FUNCTION retain_published_payroll_reviews();

-- 20261102130000_add_initial_time_tracking_lock_rollout_selections.rb
CREATE OR REPLACE FUNCTION protect_initial_time_tracking_lock_rollout() RETURNS trigger AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN
    RAISE EXCEPTION 'initial payroll lock rollout selections are immutable';
  END IF;
  PERFORM 1 FROM time_tracking_sources WHERE id = NEW.time_tracking_source_id AND source_type = 'aire_services' FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'initial payroll rollout selection requires an AIRE source';
  END IF;
  IF NEW.starts_on <= (SELECT cutoff_enforcement_starts_on FROM time_tracking_sources WHERE id = NEW.time_tracking_source_id) THEN
    RAISE EXCEPTION 'initial payroll rollout selection must be later than the legacy boundary';
  END IF;
  IF EXISTS (SELECT 1 FROM aire_payroll_calendar_periods WHERE time_tracking_source_id = NEW.time_tracking_source_id)
    OR EXISTS (SELECT 1 FROM aire_payroll_calendar_publications publications JOIN aire_payroll_calendar_periods periods ON periods.id = publications.aire_payroll_calendar_period_id WHERE periods.time_tracking_source_id = NEW.time_tracking_source_id)
    OR EXISTS (SELECT 1 FROM aire_verified_history_rollout_receipts WHERE time_tracking_source_id = NEW.time_tracking_source_id)
    OR EXISTS (SELECT 1 FROM time_tracking_imports WHERE time_tracking_source_id = NEW.time_tracking_source_id)
    OR EXISTS (SELECT 1 FROM audit_logs WHERE record_type = 'TimeTrackingSource' AND record_id = NEW.time_tracking_source_id
      AND action = 'time_tracking_source#lock_rollout_gate_passed') THEN
    RAISE EXCEPTION 'initial payroll rollout selection requires an unused, ungated source';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS initial_time_tracking_lock_rollout_immutable ON time_tracking_lock_rollout_selections;
CREATE TRIGGER initial_time_tracking_lock_rollout_immutable
  BEFORE INSERT OR UPDATE OR DELETE ON time_tracking_lock_rollout_selections
  FOR EACH ROW EXECUTE FUNCTION protect_initial_time_tracking_lock_rollout();
DROP TRIGGER IF EXISTS initial_time_tracking_lock_rollout_prevent_truncate ON time_tracking_lock_rollout_selections;
CREATE TRIGGER initial_time_tracking_lock_rollout_prevent_truncate
  BEFORE TRUNCATE ON time_tracking_lock_rollout_selections
  FOR EACH STATEMENT EXECUTE FUNCTION protect_initial_time_tracking_lock_rollout();

-- 20261103010000_review_preactivation_imports_for_initial_rollout.rb
CREATE OR REPLACE FUNCTION historical_imports_precede_rollout(source_id bigint) RETURNS boolean AS $$
  SELECT NOT EXISTS (
    SELECT 1 FROM time_tracking_imports i
    JOIN time_tracking_sources s ON s.id = i.time_tracking_source_id
    LEFT JOIN pay_periods p ON p.id = i.pay_period_id
    WHERE i.time_tracking_source_id = source_id AND NOT COALESCE(
      p.company_id = s.company_id AND p.status = 'committed'
      AND p.start_date = i.start_date AND p.end_date = i.end_date
      AND p.committed_at < s.cutoff_enforcement_starts_on
      AND i.created_at < s.cutoff_enforcement_starts_on
      AND i.end_date < s.cutoff_enforcement_starts_on
      AND i.fetch_end_date < s.cutoff_enforcement_starts_on
      AND i.raw_payload->>'source' = 'aire_services'
      AND i.raw_payload->>'allocation_contract_version' IS NULL
      AND i.raw_payload->>'overtime_policy' IS NULL
      AND i.raw_payload->>'calendar' IS NULL
      AND i.raw_payload->>'payroll_calendar_period_id' IS NULL
      AND i.raw_payload->>'target_external_pay_period_id' IS NULL
      AND (
        (i.status = 'previewed' AND i.external_batch_id IS NULL AND i.external_batch_checksum IS NULL
          AND i.contract_version IS NULL AND i.source_cutoff_at IS NULL AND i.raw_payload->'export' IS NULL)
        OR
        (i.status = 'applied' AND i.contract_version = '2.0'
          AND i.raw_payload->>'schema_version' = i.contract_version
          AND i.raw_payload->>'batch_id' = i.external_batch_id
          AND i.raw_payload->'export'->>'checksum' = i.external_batch_checksum
          AND i.source_cutoff_at < s.cutoff_enforcement_starts_on
          AND i.source_processing_status = 'committed'
          AND i.source_processing_event_occurred_at = p.committed_at)
      ), false)
  );
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION historical_import_rollout_review(source_id bigint) RETURNS jsonb AS $$
  WITH inventory AS (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'import_id', i.id, 'run_id', p.id,
      'import_sha256', encode(sha256(convert_to(to_jsonb(i)::text, 'UTF8')), 'hex'),
      'run_sha256', encode(sha256(convert_to(to_jsonb(p)::text, 'UTF8')), 'hex')
    ) ORDER BY i.id), '[]'::jsonb) AS rows
    FROM time_tracking_imports i JOIN pay_periods p ON p.id = i.pay_period_id
    WHERE i.time_tracking_source_id = source_id
  ) SELECT jsonb_build_object('inventory', rows,
    'sha256', encode(sha256(convert_to(rows::text, 'UTF8')), 'hex')) FROM inventory;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION protect_initial_time_tracking_lock_rollout() RETURNS trigger AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN
    RAISE EXCEPTION 'initial payroll lock rollout selections are immutable';
  END IF;
  PERFORM 1 FROM time_tracking_sources WHERE id = NEW.time_tracking_source_id AND source_type = 'aire_services' FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'initial payroll rollout selection requires an AIRE source';
  END IF;
  IF NEW.starts_on <= (SELECT cutoff_enforcement_starts_on FROM time_tracking_sources WHERE id = NEW.time_tracking_source_id) THEN
    RAISE EXCEPTION 'initial payroll rollout selection must be later than the legacy boundary';
  END IF;
  IF EXISTS (SELECT 1 FROM aire_payroll_calendar_periods WHERE time_tracking_source_id = NEW.time_tracking_source_id)
    OR EXISTS (SELECT 1 FROM aire_payroll_calendar_publications publications JOIN aire_payroll_calendar_periods periods ON periods.id = publications.aire_payroll_calendar_period_id WHERE periods.time_tracking_source_id = NEW.time_tracking_source_id)
    OR EXISTS (SELECT 1 FROM aire_verified_history_rollout_receipts WHERE time_tracking_source_id = NEW.time_tracking_source_id)
    OR EXISTS (SELECT 1 FROM audit_logs WHERE record_type = 'TimeTrackingSource' AND record_id = NEW.time_tracking_source_id
      AND action = 'time_tracking_source#lock_rollout_gate_passed') THEN
    RAISE EXCEPTION 'initial payroll rollout selection requires an unused, ungated source';
  END IF;
  LOCK TABLE time_tracking_imports, pay_periods IN SHARE MODE;
  IF EXISTS (SELECT 1 FROM time_tracking_imports WHERE time_tracking_source_id = NEW.time_tracking_source_id) THEN
    IF NOT historical_imports_precede_rollout(NEW.time_tracking_source_id)
      OR NEW.historical_import_review IS DISTINCT FROM historical_import_rollout_review(NEW.time_tracking_source_id) THEN
      RAISE EXCEPTION 'initial payroll rollout selection requires exact reviewed preactivation import evidence';
    END IF;
  ELSIF NEW.historical_import_review <> '{}'::jsonb THEN
    RAISE EXCEPTION 'unused historical import evidence';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
-- One-summary approval retains the exact reviewed evidence and attestation.
CREATE OR REPLACE FUNCTION protect_aire_history_review() RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    RAISE EXCEPTION 'AIRE history review audit cannot be truncated';
  END IF;
  IF OLD.approved_at IS NOT NULL THEN
    RAISE EXCEPTION 'Approved AIRE history reviews are immutable';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS aire_history_review_integrity ON aire_history_reviews;
CREATE TRIGGER aire_history_review_integrity BEFORE UPDATE OR DELETE ON aire_history_reviews
FOR EACH ROW EXECUTE FUNCTION protect_aire_history_review();
DROP TRIGGER IF EXISTS aire_history_review_prevent_truncate ON aire_history_reviews;
CREATE TRIGGER aire_history_review_prevent_truncate BEFORE TRUNCATE ON aire_history_reviews
FOR EACH STATEMENT EXECUTE FUNCTION protect_aire_history_review();
-- 20261111000000_create_aire_payroll_cutoff_overrides.rb
CREATE OR REPLACE FUNCTION protect_aire_payroll_cutoff_override()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'AIRE payroll cutoff overrides are append-only';
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS aire_payroll_cutoff_overrides_append_only ON aire_payroll_cutoff_overrides;
CREATE TRIGGER aire_payroll_cutoff_overrides_append_only
BEFORE UPDATE OR DELETE ON aire_payroll_cutoff_overrides
FOR EACH ROW EXECUTE FUNCTION protect_aire_payroll_cutoff_override();

-- 20261111120000_add_client_document_safety_and_archival.rb
-- 20261205120200_add_evidence_retained_to_client_documents.rb
-- 20261205130100_validate_and_swap_payroll_filing_record_lineage.rb
-- 20261205170100_protect_agency_notice_retained_documents.rb
-- 20261206020100_protect_form_941x_retained_documents.rb
-- 20261206030100_protect_w2c_retained_documents.rb
-- 20261207060100_protect_fulfillment_step_proof_documents.rb
CREATE OR REPLACE FUNCTION protect_retained_client_documents() RETURNS trigger AS $$
BEGIN
  IF OLD.evidence_retained = true OR
    EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id) OR
    EXISTS (SELECT 1 FROM agency_notice_documents WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
    EXISTS (SELECT 1 FROM agency_notice_events WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
    EXISTS (SELECT 1 FROM form_941x_corrections WHERE company_id = OLD.company_id AND (external_original_document_id = OLD.id OR statute_extension_document_id = OLD.id)) OR
    EXISTS (SELECT 1 FROM w2c_correction_batches WHERE company_id = OLD.company_id AND (ssa_external_original_document_id = OLD.id OR drt_external_original_document_id = OLD.id)) OR
    EXISTS (SELECT 1 FROM pay_period_fulfillment_steps WHERE company_id = OLD.company_id AND proof_document_id = OLD.id) OR
    EXISTS (SELECT 1 FROM pay_period_fulfillment_step_events WHERE company_id = OLD.company_id AND client_document_id = OLD.id) THEN
    RAISE EXCEPTION 'Retained compliance evidence cannot be deleted';
  END IF;
  IF OLD.archived_at IS NOT NULL OR
    EXISTS (SELECT 1 FROM client_portal_messages WHERE client_document_id = OLD.id) OR
    EXISTS (SELECT 1 FROM employee_document_requirements WHERE client_document_id = OLD.id) OR
    EXISTS (SELECT 1 FROM employee_document_requirement_events WHERE client_document_id = OLD.id) OR
    EXISTS (SELECT 1 FROM payroll_filing_events WHERE evidence_document_id = OLD.id) THEN
    RAISE EXCEPTION 'Retained portal files must be archived, not deleted';
  END IF;
  RETURN OLD;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS retained_client_documents_delete ON client_documents;
CREATE TRIGGER retained_client_documents_delete BEFORE DELETE ON client_documents
  FOR EACH ROW EXECUTE FUNCTION protect_retained_client_documents();

CREATE OR REPLACE FUNCTION protect_hard_retained_client_documents_update() RETURNS trigger AS $$
BEGIN
  IF OLD.evidence_retained = true AND NEW.evidence_retained = false THEN
    RAISE EXCEPTION 'Retained compliance evidence flag cannot be cleared';
  END IF;
  IF OLD.archived_at IS NULL AND NEW.archived_at IS NOT NULL THEN
    PERFORM 1 FROM client_documents WHERE id = OLD.id FOR UPDATE;
    IF OLD.evidence_retained = true OR NEW.evidence_retained = true OR
      EXISTS (SELECT 1 FROM payroll_filing_events WHERE company_id = OLD.company_id AND evidence_document_id = OLD.id) OR
      EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id) OR
      EXISTS (SELECT 1 FROM agency_notice_documents WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
      EXISTS (SELECT 1 FROM agency_notice_events WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
      EXISTS (SELECT 1 FROM form_941x_corrections WHERE company_id = OLD.company_id AND (external_original_document_id = OLD.id OR statute_extension_document_id = OLD.id)) OR
      EXISTS (SELECT 1 FROM w2c_correction_batches WHERE company_id = OLD.company_id AND (ssa_external_original_document_id = OLD.id OR drt_external_original_document_id = OLD.id)) OR
      EXISTS (SELECT 1 FROM pay_period_fulfillment_steps WHERE company_id = OLD.company_id AND proof_document_id = OLD.id) OR
      EXISTS (SELECT 1 FROM pay_period_fulfillment_step_events WHERE company_id = OLD.company_id AND client_document_id = OLD.id) THEN
      RAISE EXCEPTION 'Retained compliance evidence cannot be archived';
    END IF;
  END IF;
  IF OLD.evidence_retained = false AND NEW.evidence_retained = true AND NEW.archived_at IS NOT NULL THEN
    RAISE EXCEPTION 'Archived files cannot be marked as retained compliance evidence';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS hard_retained_client_documents_update ON client_documents;
CREATE TRIGGER hard_retained_client_documents_update BEFORE UPDATE ON client_documents
  FOR EACH ROW EXECUTE FUNCTION protect_hard_retained_client_documents_update();

CREATE OR REPLACE FUNCTION protect_payroll_filing_records_lineage() RETURNS trigger AS $$
DECLARE
  doc_archived_at timestamp without time zone;
  parent_row payroll_filing_records%ROWTYPE;
BEGIN
  IF NEW.external_original_document_id IS NOT NULL
    AND (TG_OP = 'INSERT' OR NEW.external_original_document_id IS DISTINCT FROM OLD.external_original_document_id) THEN
    PERFORM 1 FROM companies WHERE id = NEW.company_id FOR KEY SHARE;
    SELECT archived_at INTO doc_archived_at
    FROM client_documents
    WHERE id = NEW.external_original_document_id
      AND company_id = NEW.company_id
    FOR SHARE;
    IF FOUND AND doc_archived_at IS NOT NULL THEN
      RAISE EXCEPTION 'External original evidence document must be active and unarchived'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  IF NEW.supersedes_filing_record_id IS NOT NULL
    AND (
      TG_OP = 'INSERT'
      OR NEW.supersedes_filing_record_id IS DISTINCT FROM OLD.supersedes_filing_record_id
      OR NEW.company_id IS DISTINCT FROM OLD.company_id
      OR NEW.filing_kind IS DISTINCT FROM OLD.filing_kind
      OR NEW.filing_type IS DISTINCT FROM OLD.filing_type
      OR NEW.tax_year IS DISTINCT FROM OLD.tax_year
      OR NEW.quarter IS DISTINCT FROM OLD.quarter
      OR NEW.agency IS DISTINCT FROM OLD.agency
      OR NEW.sequence_number IS DISTINCT FROM OLD.sequence_number
    ) THEN
    PERFORM 1 FROM companies WHERE id = NEW.company_id FOR KEY SHARE;
    SELECT * INTO parent_row
    FROM payroll_filing_records
    WHERE id = NEW.supersedes_filing_record_id
      AND company_id = NEW.company_id
    FOR SHARE;
    IF FOUND THEN
      IF NEW.filing_kind = 'original' THEN
        IF parent_row.filing_kind <> 'original'
          OR parent_row.filing_type <> NEW.filing_type
          OR parent_row.tax_year <> NEW.tax_year
          OR parent_row.quarter IS DISTINCT FROM NEW.quarter
          OR parent_row.agency <> NEW.agency
          OR parent_row.sequence_number >= NEW.sequence_number THEN
          RAISE EXCEPTION 'Replacement original must supersede an earlier original for the same filing identity'
            USING ERRCODE = 'check_violation';
        END IF;
      ELSIF NEW.filing_kind = 'amendment' THEN
        IF parent_row.filing_type <> NEW.filing_type
          OR parent_row.tax_year <> NEW.tax_year
          OR parent_row.quarter IS DISTINCT FROM NEW.quarter
          OR (parent_row.agency <> NEW.agency AND NOT (NEW.filing_type = 'w2_gu_w3_ss' AND parent_row.agency = 'legacy')) THEN
          RAISE EXCEPTION 'Amendment must supersede a filing record for the same filing period and type'
            USING ERRCODE = 'check_violation';
        END IF;
      END IF;
    END IF;
  END IF;

  IF TG_OP = 'INSERT' THEN
    RETURN NEW;
  END IF;

  IF EXISTS (
    SELECT 1 FROM payroll_filing_records child
    WHERE child.company_id = OLD.company_id
      AND child.filing_kind = 'amendment'
      AND child.supersedes_filing_record_id = OLD.id
  ) THEN
    IF NEW.superseded_at IS NOT NULL AND OLD.superseded_at IS NULL THEN
      RAISE EXCEPTION 'Filing record cannot be superseded once an amendment exists';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status IN ('needs_correction', 'submitted') THEN
      RAISE EXCEPTION 'Filing record with an amendment cannot transition from % to %', OLD.status, NEW.status;
    END IF;
  END IF;

  IF EXISTS (
    SELECT 1 FROM payroll_filing_records child
    WHERE child.company_id = OLD.company_id
      AND child.supersedes_filing_record_id = OLD.id
  ) AND (
    NEW.company_id IS DISTINCT FROM OLD.company_id
    OR NEW.filing_type IS DISTINCT FROM OLD.filing_type
    OR NEW.tax_year IS DISTINCT FROM OLD.tax_year
    OR NEW.quarter IS DISTINCT FROM OLD.quarter
    OR NEW.agency IS DISTINCT FROM OLD.agency
    OR NEW.filing_kind IS DISTINCT FROM OLD.filing_kind
    OR NEW.sequence_number IS DISTINCT FROM OLD.sequence_number
  ) THEN
    RAISE EXCEPTION 'Filing record identity cannot change once referenced by a replacement or amendment'
      USING ERRCODE = 'check_violation';
  END IF;

  IF OLD.lineage_preserved = false AND NEW.lineage_preserved = false THEN
    IF OLD.superseded_at IS NOT NULL OR NEW.superseded_at IS NOT NULL THEN
      RAISE EXCEPTION 'Superseded filing records must preserve lineage';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.lineage_preserved = true AND NEW.lineage_preserved = false THEN
    RAISE EXCEPTION 'Preserved filing lineage flag cannot be cleared';
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
    OR NEW.company_id IS DISTINCT FROM OLD.company_id
    OR NEW.filing_type IS DISTINCT FROM OLD.filing_type
    OR NEW.tax_year IS DISTINCT FROM OLD.tax_year
    OR NEW.quarter IS DISTINCT FROM OLD.quarter
    OR NEW.agency IS DISTINCT FROM OLD.agency
    OR NEW.filing_kind IS DISTINCT FROM OLD.filing_kind
    OR NEW.sequence_number IS DISTINCT FROM OLD.sequence_number
    OR NEW.amendment_track IS DISTINCT FROM OLD.amendment_track
    OR NEW.supersedes_filing_record_id IS DISTINCT FROM OLD.supersedes_filing_record_id
    OR NEW.effective_baseline_filing_record_id IS DISTINCT FROM OLD.effective_baseline_filing_record_id
    OR NEW.correction_group_id IS DISTINCT FROM OLD.correction_group_id
    OR NEW.submitted_at IS DISTINCT FROM OLD.submitted_at
    OR NEW.confirmation_number IS DISTINCT FROM OLD.confirmation_number
    OR NEW.source_snapshot IS DISTINCT FROM OLD.source_snapshot
    OR NEW.source_fingerprint IS DISTINCT FROM OLD.source_fingerprint
    OR NEW.external_original_reference IS DISTINCT FROM OLD.external_original_reference
    OR NEW.external_original_document_id IS DISTINCT FROM OLD.external_original_document_id
    OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'Preserved filing submission evidence is immutable';
  END IF;

  IF OLD.superseded_at IS NOT NULL THEN
    RAISE EXCEPTION 'Superseded filing records are immutable';
  END IF;

  IF NEW.superseded_at IS NOT NULL THEN
    IF OLD.filing_kind <> 'original'
      OR OLD.status NOT IN ('rejected', 'accepted_with_errors', 'needs_correction')
      OR NEW.status IS DISTINCT FROM OLD.status
      OR NEW.resolved_at IS DISTINCT FROM OLD.resolved_at
      OR NEW.lineage_preserved <> true THEN
      RAISE EXCEPTION 'Filing record cannot be superseded in its current state';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF OLD.status = 'submitted' AND NEW.status IN ('accepted', 'accepted_with_errors', 'rejected') THEN
      RETURN NEW;
    ELSIF OLD.status IN ('accepted', 'accepted_with_errors')
      AND NEW.status = 'needs_correction'
      AND NEW.resolved_at IS NOT DISTINCT FROM OLD.resolved_at THEN
      RETURN NEW;
    ELSE
      RAISE EXCEPTION 'Invalid status transition for preserved filing record from % to %', OLD.status, NEW.status;
    END IF;
  END IF;

  IF NEW.resolved_at IS DISTINCT FROM OLD.resolved_at THEN
    RAISE EXCEPTION 'Preserved filing resolution timestamp can only change on outcome transition';
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS payroll_filing_records_lineage_immutability ON payroll_filing_records;
CREATE TRIGGER payroll_filing_records_lineage_immutability BEFORE INSERT OR UPDATE ON payroll_filing_records
  FOR EACH ROW EXECUTE FUNCTION protect_payroll_filing_records_lineage();

CREATE OR REPLACE FUNCTION enforce_payroll_filing_record_supersession_replacement() RETURNS trigger AS $$
DECLARE
  current_row payroll_filing_records%ROWTYPE;
  parent_row payroll_filing_records%ROWTYPE;
BEGIN
  SELECT * INTO current_row
  FROM payroll_filing_records
  WHERE id = NEW.id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  IF current_row.superseded_at IS NOT NULL THEN
    IF current_row.filing_kind <> 'original'
      OR current_row.lineage_preserved <> true
      OR NOT EXISTS (
        SELECT 1 FROM payroll_filing_records repl
        WHERE repl.company_id = current_row.company_id
          AND repl.filing_kind = 'original'
          AND repl.filing_type = current_row.filing_type
          AND repl.tax_year = current_row.tax_year
          AND repl.quarter IS NOT DISTINCT FROM current_row.quarter
          AND repl.agency = current_row.agency
          AND repl.supersedes_filing_record_id = current_row.id
          AND repl.sequence_number > current_row.sequence_number
      ) THEN
      RAISE EXCEPTION 'Superseded original filing record requires a replacement original'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  IF current_row.filing_kind = 'original' AND current_row.supersedes_filing_record_id IS NOT NULL THEN
    SELECT * INTO parent_row
    FROM payroll_filing_records
    WHERE id = current_row.supersedes_filing_record_id
      AND company_id = current_row.company_id;

    IF NOT FOUND
      OR parent_row.superseded_at IS NULL
      OR parent_row.lineage_preserved <> true
      OR parent_row.filing_kind <> 'original'
      OR parent_row.filing_type <> current_row.filing_type
      OR parent_row.tax_year <> current_row.tax_year
      OR parent_row.quarter IS DISTINCT FROM current_row.quarter
      OR parent_row.agency <> current_row.agency
      OR parent_row.sequence_number >= current_row.sequence_number THEN
      RAISE EXCEPTION 'Replacement original requires a superseded, lineage-preserved predecessor for the same filing identity'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  RETURN NULL;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS payroll_filing_records_supersession_replacement ON payroll_filing_records;
CREATE CONSTRAINT TRIGGER payroll_filing_records_supersession_replacement
  AFTER INSERT OR UPDATE OF superseded_at, filing_kind, supersedes_filing_record_id ON payroll_filing_records
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  WHEN (((new.superseded_at IS NOT NULL) OR (((new.filing_kind)::text = 'original'::text) AND (new.supersedes_filing_record_id IS NOT NULL))))
  EXECUTE FUNCTION enforce_payroll_filing_record_supersession_replacement();

CREATE OR REPLACE FUNCTION enforce_payroll_filing_record_supersession_replacement_delete() RETURNS trigger AS $$
DECLARE
  pred payroll_filing_records%ROWTYPE;
BEGIN
  IF OLD.filing_kind = 'original' AND OLD.supersedes_filing_record_id IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(
      hashtext('payroll_filing_supersession:' || OLD.company_id::text),
      hashtext(OLD.supersedes_filing_record_id::text)
    );

    SELECT * INTO pred
    FROM payroll_filing_records
    WHERE id = OLD.supersedes_filing_record_id
      AND company_id = OLD.company_id
      AND superseded_at IS NOT NULL;

    IF FOUND AND NOT EXISTS (
      SELECT 1 FROM payroll_filing_records rep
      WHERE rep.company_id = OLD.company_id
        AND rep.filing_kind = 'original'
        AND rep.supersedes_filing_record_id = OLD.supersedes_filing_record_id
        AND rep.filing_type = pred.filing_type
        AND rep.tax_year = pred.tax_year
        AND rep.quarter IS NOT DISTINCT FROM pred.quarter
        AND rep.agency = pred.agency
        AND rep.sequence_number > pred.sequence_number
    ) THEN
      RAISE EXCEPTION 'Cannot delete the sole replacement for a superseded filing record'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  RETURN NULL;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS payroll_filing_records_supersession_replacement_delete ON payroll_filing_records;
CREATE CONSTRAINT TRIGGER payroll_filing_records_supersession_replacement_delete
  AFTER DELETE ON payroll_filing_records
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  WHEN ((((old.filing_kind)::text = 'original'::text) AND (old.supersedes_filing_record_id IS NOT NULL)))
  EXECUTE FUNCTION enforce_payroll_filing_record_supersession_replacement_delete();

-- 20261122113000_create_employee_notes.rb
CREATE OR REPLACE FUNCTION protect_employee_notes_update()
RETURNS trigger AS $$
BEGIN
  IF OLD.hidden_at IS NOT NULL THEN
    RAISE EXCEPTION 'Hidden employee notes cannot be modified'
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF NEW.body IS DISTINCT FROM OLD.body
    OR NEW.company_id IS DISTINCT FROM OLD.company_id
    OR NEW.employee_id IS DISTINCT FROM OLD.employee_id
    OR NEW.created_by_id IS DISTINCT FROM OLD.created_by_id
    OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'Employee notes are append-only; immutable columns cannot be updated'
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS employee_notes_prevent_immutable_update ON employee_notes;
CREATE TRIGGER employee_notes_prevent_immutable_update
BEFORE UPDATE ON employee_notes
FOR EACH ROW EXECUTE FUNCTION protect_employee_notes_update();

CREATE OR REPLACE FUNCTION protect_employee_notes_delete()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'Employee notes cannot be deleted; hide the note instead'
    USING ERRCODE = 'integrity_constraint_violation';
END;
$$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS employee_notes_prevent_delete ON employee_notes;
CREATE TRIGGER employee_notes_prevent_delete
BEFORE DELETE ON employee_notes
FOR EACH ROW EXECUTE FUNCTION protect_employee_notes_delete();

-- 20261123150300_allow_company_backfill_on_payroll_evidence.rb
CREATE OR REPLACE FUNCTION prevent_check_evidence_mutation()
RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    -- Company ownership is the only field a legacy evidence row may gain.
    IF to_jsonb(OLD)->>'company_id' IS NULL AND to_jsonb(NEW)->>'company_id' IS NOT NULL
       AND (to_jsonb(NEW) - 'company_id') = (to_jsonb(OLD) - 'company_id') THEN
      RETURN NEW;
    END IF;
  END IF;
  RAISE EXCEPTION '% records are append-only', TG_TABLE_NAME;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION protect_financial_correction_source_evidence() RETURNS trigger AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Financial correction Source evidence is append-only';
  END IF;
  -- Company ownership is the only field a legacy evidence row may gain.
  IF to_jsonb(OLD)->>'company_id' IS NULL AND to_jsonb(NEW)->>'company_id' IS NOT NULL
     AND (to_jsonb(NEW) - 'company_id') = (to_jsonb(OLD) - 'company_id') THEN
    RETURN NEW;
  END IF;
  IF (to_jsonb(NEW) - ARRAY['accepted_receipt','accepted_at','updated_at']) IS DISTINCT FROM
     (to_jsonb(OLD) - ARRAY['accepted_receipt','accepted_at','updated_at']) OR
     (OLD.accepted_receipt <> '{}'::jsonb AND (NEW.accepted_receipt IS DISTINCT FROM OLD.accepted_receipt OR NEW.accepted_at IS DISTINCT FROM OLD.accepted_at)) THEN
    RAISE EXCEPTION 'Financial correction Source evidence is immutable';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION protect_financial_correction_origin_and_outbox() RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    IF EXISTS (SELECT 1 FROM aire_payroll_entry_acknowledgements WHERE financial_correction_link_id IS NOT NULL) THEN
      RAISE EXCEPTION 'Financial correction outbox is append-only';
    END IF;
    RETURN NULL;
  END IF;
  IF TG_OP = 'DELETE' THEN
    IF OLD.financial_correction_link_id IS NOT NULL THEN
      RAISE EXCEPTION 'Financial correction outbox is append-only';
    END IF;
    RETURN OLD;
  END IF;
  IF TG_TABLE_NAME = 'payroll_items' THEN
    IF OLD.financial_correction_origin_item_id IS NOT NULL AND NEW.financial_correction_origin_item_id IS DISTINCT FROM OLD.financial_correction_origin_item_id THEN
      RAISE EXCEPTION 'Financial correction origin is immutable';
    END IF;
  ELSE
    -- Company ownership is the only field a legacy evidence row may gain.
    IF to_jsonb(OLD)->>'company_id' IS NULL AND to_jsonb(NEW)->>'company_id' IS NOT NULL
       AND (to_jsonb(NEW) - 'company_id') = (to_jsonb(OLD) - 'company_id') THEN
      RETURN NEW;
    END IF;
    IF NEW.financial_correction_link_id IS DISTINCT FROM OLD.financial_correction_link_id OR NEW.wire_payload IS DISTINCT FROM OLD.wire_payload OR
       (OLD.financial_correction_link_id IS NOT NULL AND
        (to_jsonb(NEW) - ARRAY['delivered_at','enqueued_at','last_error','updated_at']) IS DISTINCT FROM
        (to_jsonb(OLD) - ARRAY['delivered_at','enqueued_at','last_error','updated_at'])) THEN
      RAISE EXCEPTION 'Financial correction outbox payload is immutable';
    END IF;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 20261123150500_keep_import_rollout_digest_stable.rb
CREATE OR REPLACE FUNCTION historical_import_rollout_review(source_id bigint) RETURNS jsonb AS $$
  WITH inventory AS (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'import_id', i.id, 'run_id', p.id,
      'import_sha256', encode(sha256(convert_to((to_jsonb(i) - 'company_id')::text, 'UTF8')), 'hex'),
      'run_sha256', encode(sha256(convert_to(to_jsonb(p)::text, 'UTF8')), 'hex')
    ) ORDER BY i.id), '[]'::jsonb) AS rows
    FROM time_tracking_imports i JOIN pay_periods p ON p.id = i.pay_period_id
    WHERE i.time_tracking_source_id = source_id
  ) SELECT jsonb_build_object('inventory', rows,
    'sha256', encode(sha256(convert_to(rows::text, 'UTF8')), 'hex')) FROM inventory;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION protect_financial_correction_source_evidence() RETURNS trigger AS $$
DECLARE
  mutable_fields text[] := ARRAY['accepted_receipt','accepted_at','updated_at'];
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Financial correction Source evidence is append-only';
  END IF;
  -- The composite FK checks the first assignment, including on a normal save.
  IF OLD.company_id IS NULL THEN
    mutable_fields := array_append(mutable_fields, 'company_id');
  END IF;
  IF (to_jsonb(NEW) - mutable_fields) IS DISTINCT FROM
     (to_jsonb(OLD) - mutable_fields) OR
     (OLD.accepted_receipt <> '{}'::jsonb AND (NEW.accepted_receipt IS DISTINCT FROM OLD.accepted_receipt OR NEW.accepted_at IS DISTINCT FROM OLD.accepted_at)) THEN
    RAISE EXCEPTION 'Financial correction Source evidence is immutable';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION protect_financial_correction_origin_and_outbox() RETURNS trigger AS $$
DECLARE
  mutable_fields text[] := ARRAY['delivered_at','enqueued_at','last_error','updated_at'];
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    IF EXISTS (SELECT 1 FROM aire_payroll_entry_acknowledgements WHERE financial_correction_link_id IS NOT NULL) THEN
      RAISE EXCEPTION 'Financial correction outbox is append-only';
    END IF;
    RETURN NULL;
  END IF;
  IF TG_OP = 'DELETE' THEN
    IF OLD.financial_correction_link_id IS NOT NULL THEN
      RAISE EXCEPTION 'Financial correction outbox is append-only';
    END IF;
    RETURN OLD;
  END IF;
  IF TG_TABLE_NAME = 'payroll_items' THEN
    IF OLD.financial_correction_origin_item_id IS NOT NULL AND NEW.financial_correction_origin_item_id IS DISTINCT FROM OLD.financial_correction_origin_item_id THEN
      RAISE EXCEPTION 'Financial correction origin is immutable';
    END IF;
  ELSE
    -- The composite FK checks the first assignment, including on a normal save.
    IF OLD.company_id IS NULL THEN
      mutable_fields := array_append(mutable_fields, 'company_id');
    END IF;
    IF NEW.financial_correction_link_id IS DISTINCT FROM OLD.financial_correction_link_id OR NEW.wire_payload IS DISTINCT FROM OLD.wire_payload OR
       (OLD.financial_correction_link_id IS NOT NULL AND
        (to_jsonb(NEW) - mutable_fields) IS DISTINCT FROM
        (to_jsonb(OLD) - mutable_fields)) THEN
      RAISE EXCEPTION 'Financial correction outbox payload is immutable';
    END IF;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 20261125160000_add_demo_test_workspace_purpose.rb (updated by 20261127170000_prepare_demo_company_shape_migration.rb)
CREATE OR REPLACE FUNCTION prevent_demo_company_conversion() RETURNS trigger AS $$
DECLARE
  old_is_demo boolean := COALESCE(OLD.demo, false) OR COALESCE(OLD.test_workspace_purpose, '') = 'demo';
  old_is_legacy_demo boolean := NOT COALESCE(OLD.demo, false)
    AND OLD.payroll_environment = 'migration_rehearsal'
    AND COALESCE(OLD.test_workspace_purpose, '') = 'demo'
    AND OLD.migration_source_company_id IS NULL
    AND OLD.migration_source_batch_id IS NULL
    AND OLD.test_workspace_expires_at IS NULL
    AND OLD.test_workspace_archived_at IS NULL
    AND OLD.test_workspace_sealed_at IS NULL;
  new_is_flag_demo boolean := NEW.demo IS TRUE
    AND NEW.payroll_environment = 'live'
    AND NEW.test_workspace_purpose IS NULL
    AND NEW.migration_rehearsal_status IS NULL
    AND NEW.migration_source_company_id IS NULL
    AND NEW.migration_source_batch_id IS NULL
    AND NEW.migration_rehearsal_created_by_id IS NULL
    AND NEW.migration_rehearsal_created_at IS NULL
    AND NEW.migration_rehearsal_completed_at IS NULL
    AND NEW.migration_rehearsal_error IS NULL
    AND NEW.test_workspace_expires_at IS NULL
    AND NEW.test_workspace_archived_at IS NULL
    AND NEW.test_workspace_sealed_at IS NULL;
  old_is_flag_demo boolean := OLD.demo IS TRUE
    AND OLD.payroll_environment = 'live'
    AND OLD.test_workspace_purpose IS NULL;
  new_is_legacy_demo boolean := NEW.demo IS FALSE
    AND NEW.payroll_environment = 'migration_rehearsal'
    AND COALESCE(NEW.test_workspace_purpose, '') = 'demo'
    AND NEW.migration_rehearsal_status = 'ready'
    AND NEW.migration_source_company_id IS NULL
    AND NEW.migration_source_batch_id IS NULL
    AND NEW.test_workspace_expires_at IS NULL
    AND NEW.test_workspace_archived_at IS NULL
    AND NEW.test_workspace_sealed_at IS NULL;
  caller_is_owner boolean := COALESCE(
    pg_has_role(current_user, (SELECT relowner FROM pg_class WHERE oid = TG_RELID), 'USAGE')
    AND pg_has_role(session_user, (SELECT relowner FROM pg_class WHERE oid = TG_RELID), 'USAGE'),
    false
  );
  migration_op text := COALESCE(current_setting('app.demo_shape_migration_op', true), '');
  manifest_unchanged boolean := OLD.test_workspace_manifest IS NOT DISTINCT FROM NEW.test_workspace_manifest;
  converting_legacy_demo boolean := COALESCE(
    caller_is_owner AND migration_op = 'convert' AND old_is_legacy_demo AND new_is_flag_demo AND manifest_unchanged,
    false
  );
  reverting_flag_demo boolean := COALESCE(
    caller_is_owner AND migration_op = 'revert' AND old_is_flag_demo AND new_is_legacy_demo AND manifest_unchanged,
    false
  );
BEGIN
  IF NOT (converting_legacy_demo OR reverting_flag_demo) AND (
    OLD.demo IS DISTINCT FROM NEW.demo
    OR (COALESCE(OLD.test_workspace_purpose, '') = 'demo') <> (COALESCE(NEW.test_workspace_purpose, '') = 'demo')
    OR (old_is_demo AND OLD.payroll_environment IS DISTINCT FROM NEW.payroll_environment)
  ) THEN
    RAISE EXCEPTION 'demo companies cannot be converted to or from another company type'
      USING ERRCODE = 'check_violation';
  END IF;
  IF old_is_demo
    AND (OLD.test_workspace_manifest ->> 'demo_fixture_key') IS DISTINCT FROM (NEW.test_workspace_manifest ->> 'demo_fixture_key') THEN
    RAISE EXCEPTION 'demo fixture keys are immutable'
      USING ERRCODE = 'check_violation';
  END IF;
  IF (converting_legacy_demo OR reverting_flag_demo)
    AND OLD.test_workspace_manifest IS DISTINCT FROM NEW.test_workspace_manifest THEN
    RAISE EXCEPTION 'demo manifest cannot change during shape migration'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS companies_demo_shape_immutable ON companies;
CREATE TRIGGER companies_demo_shape_immutable
BEFORE UPDATE OF demo, payroll_environment, test_workspace_purpose, test_workspace_manifest ON companies
FOR EACH ROW
EXECUTE FUNCTION prevent_demo_company_conversion();

-- 20261127170000_prepare_demo_company_shape_migration.rb
CREATE OR REPLACE FUNCTION prevent_demo_company_external_records() RETURNS trigger AS $$
DECLARE
  v_purpose text;
BEGIN
  SELECT test_workspace_purpose INTO v_purpose
  FROM companies
  WHERE id = NEW.company_id
  FOR KEY SHARE;
  IF COALESCE(v_purpose, '') = 'demo' THEN
    RAISE EXCEPTION '% cannot belong to a demo company', TG_TABLE_NAME
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION prevent_demo_shape_conversion_tampering() RETURNS trigger AS $$
DECLARE
  caller_is_owner boolean := COALESCE(
    pg_has_role(current_user, (SELECT relowner FROM pg_class WHERE oid = TG_RELID), 'USAGE')
    AND pg_has_role(session_user, (SELECT relowner FROM pg_class WHERE oid = TG_RELID), 'USAGE'),
    false
  );
  migration_op text := COALESCE(current_setting('app.demo_shape_migration_op', true), '');
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NOT (caller_is_owner AND migration_op = 'convert' AND NEW.reverted_at IS NULL AND NEW.reverted_by_id IS NULL) THEN
      RAISE EXCEPTION 'demo_shape_conversions can only be written by demo shape conversion'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NOT (
      caller_is_owner
      AND migration_op = 'revert'
      AND OLD.reverted_at IS NULL
      AND NEW.reverted_at IS NOT NULL
      AND OLD.id IS NOT DISTINCT FROM NEW.id
      AND OLD.organization_id IS NOT DISTINCT FROM NEW.organization_id
      AND OLD.company_id IS NOT DISTINCT FROM NEW.company_id
      AND OLD.actor_id IS NOT DISTINCT FROM NEW.actor_id
      AND OLD.before_company_shape IS NOT DISTINCT FROM NEW.before_company_shape
      AND OLD.before_link_environments IS NOT DISTINCT FROM NEW.before_link_environments
      AND OLD.after_company_shape IS NOT DISTINCT FROM NEW.after_company_shape
      AND OLD.converted_at IS NOT DISTINCT FROM NEW.converted_at
      AND OLD.created_at IS NOT DISTINCT FROM NEW.created_at
    ) THEN
      RAISE EXCEPTION 'demo_shape_conversions rows are append-only'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  ELSE
    RAISE EXCEPTION 'demo_shape_conversions rows are append-only'
      USING ERRCODE = 'check_violation';
  END IF;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS demo_shape_conversions_append_only ON demo_shape_conversions;
CREATE TRIGGER demo_shape_conversions_append_only
BEFORE INSERT OR UPDATE OR DELETE ON demo_shape_conversions
FOR EACH ROW
EXECUTE FUNCTION prevent_demo_shape_conversion_tampering();

DROP TRIGGER IF EXISTS payroll_filing_records_refuse_demo_company ON payroll_filing_records;
CREATE TRIGGER payroll_filing_records_refuse_demo_company
BEFORE INSERT OR UPDATE OF company_id ON payroll_filing_records
FOR EACH ROW
EXECUTE FUNCTION prevent_demo_company_external_records();

DROP TRIGGER IF EXISTS payroll_filing_events_refuse_demo_company ON payroll_filing_events;
CREATE TRIGGER payroll_filing_events_refuse_demo_company
BEFORE INSERT OR UPDATE OF company_id ON payroll_filing_events
FOR EACH ROW
EXECUTE FUNCTION prevent_demo_company_external_records();

DROP TRIGGER IF EXISTS payroll_liability_postings_refuse_demo_company ON payroll_liability_postings;
CREATE TRIGGER payroll_liability_postings_refuse_demo_company
BEFORE INSERT OR UPDATE OF company_id ON payroll_liability_postings
FOR EACH ROW
EXECUTE FUNCTION prevent_demo_company_external_records();

DROP TRIGGER IF EXISTS payroll_liability_entries_refuse_demo_company ON payroll_liability_entries;
CREATE TRIGGER payroll_liability_entries_refuse_demo_company
BEFORE INSERT OR UPDATE OF company_id ON payroll_liability_entries
FOR EACH ROW
EXECUTE FUNCTION prevent_demo_company_external_records();

-- 20261127150000_harden_demo_flag_db_guards.rb
CREATE OR REPLACE FUNCTION prevent_demo_company_time_tracking_source() RETURNS trigger AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM companies
    WHERE id = NEW.company_id
      AND (demo = true OR COALESCE(test_workspace_purpose, '') = 'demo')
  ) THEN
    RAISE EXCEPTION '% cannot belong to a demo company', TG_TABLE_NAME
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS time_tracking_sources_refuse_demo_company ON time_tracking_sources;
CREATE TRIGGER time_tracking_sources_refuse_demo_company
BEFORE INSERT OR UPDATE OF company_id ON time_tracking_sources
FOR EACH ROW
EXECUTE FUNCTION prevent_demo_company_time_tracking_source();

-- 20261125210000_refuse_demo_company_non_employee_checks.rb
DROP TRIGGER IF EXISTS non_employee_checks_refuse_demo_company ON non_employee_checks;
CREATE TRIGGER non_employee_checks_refuse_demo_company
BEFORE INSERT OR UPDATE OF company_id ON non_employee_checks
FOR EACH ROW
EXECUTE FUNCTION prevent_demo_company_external_records();

-- 20261126000400_prevent_delivery_disclosure_mutation.rb
CREATE OR REPLACE FUNCTION prevent_delivery_disclosure_mutation() RETURNS trigger AS $$
BEGIN
  IF NEW.kind IS DISTINCT FROM OLD.kind
    OR NEW.version IS DISTINCT FROM OLD.version
    OR NEW.title IS DISTINCT FROM OLD.title
    OR NEW.text IS DISTINCT FROM OLD.text
    OR NEW.digest IS DISTINCT FROM OLD.digest
    OR NEW.status IS DISTINCT FROM OLD.status
    OR NEW.published_at IS DISTINCT FROM OLD.published_at
  THEN
    RAISE EXCEPTION 'delivery_disclosures rows are immutable; insert a new version instead'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS delivery_disclosures_immutable ON delivery_disclosures;
CREATE TRIGGER delivery_disclosures_immutable
BEFORE UPDATE OF kind, version, title, text, digest, status, published_at ON delivery_disclosures
FOR EACH ROW
EXECUTE FUNCTION prevent_delivery_disclosure_mutation();

-- 20261126050000_allow_demo_employee_account_links.rb
CREATE OR REPLACE FUNCTION employee_account_links_live_or_demo_company() RETURNS trigger AS $$
BEGIN
  IF NEW.payroll_environment <> 'live' AND NOT EXISTS (
    SELECT 1 FROM companies
    WHERE id = NEW.company_id AND payroll_environment = 'migration_rehearsal'
      AND COALESCE(test_workspace_purpose, '') = 'demo'
  ) THEN
    RAISE EXCEPTION 'employee_account_links must belong to a live or demo company'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_account_links_live_or_demo_company ON employee_account_links;
CREATE TRIGGER employee_account_links_live_or_demo_company
BEFORE INSERT OR UPDATE OF company_id, payroll_environment ON employee_account_links
FOR EACH ROW
EXECUTE FUNCTION employee_account_links_live_or_demo_company();

-- 20261126060100_create_employee_app_early_access_windows.rb
CREATE OR REPLACE FUNCTION protect_employee_app_early_access_window() RETURNS trigger AS $$
BEGIN
  IF NEW.organization_id IS DISTINCT FROM OLD.organization_id
    OR NEW.company_ids IS DISTINCT FROM OLD.company_ids
    OR NEW.expires_on IS DISTINCT FROM OLD.expires_on
    OR NEW.reason IS DISTINCT FROM OLD.reason
    OR NEW.set_by_id IS DISTINCT FROM OLD.set_by_id
    OR NEW.created_at IS DISTINCT FROM OLD.created_at
    OR OLD.ended_at IS NOT NULL
    OR OLD.retired_at IS NOT NULL
    OR (NEW.ended_at IS NOT NULL AND NEW.retired_at IS NOT NULL)
  THEN
    RAISE EXCEPTION 'employee_app_early_access_windows rows can only be ended or retired once; set a new window instead'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_app_early_access_windows_immutable ON employee_app_early_access_windows;
CREATE TRIGGER employee_app_early_access_windows_immutable
BEFORE UPDATE ON employee_app_early_access_windows
FOR EACH ROW
EXECUTE FUNCTION protect_employee_app_early_access_window();

CREATE OR REPLACE FUNCTION prevent_employee_app_early_access_window_delete() RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'employee_app_early_access_windows rows are kept for the audit history'
    USING ERRCODE = 'check_violation';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_app_early_access_windows_no_delete ON employee_app_early_access_windows;
CREATE TRIGGER employee_app_early_access_windows_no_delete
BEFORE DELETE ON employee_app_early_access_windows
FOR EACH ROW
EXECUTE FUNCTION prevent_employee_app_early_access_window_delete();

-- 20261126060300_create_employee_terms_versions.rb
CREATE OR REPLACE FUNCTION prevent_employee_terms_version_mutation() RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'employee_terms_versions rows are immutable; insert a new version instead'
    USING ERRCODE = 'check_violation';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_terms_versions_immutable ON employee_terms_versions;
CREATE TRIGGER employee_terms_versions_immutable
BEFORE UPDATE OR DELETE ON employee_terms_versions
FOR EACH ROW
EXECUTE FUNCTION prevent_employee_terms_version_mutation();

-- 20261126060400_create_employee_app_activations.rb
CREATE OR REPLACE FUNCTION protect_employee_app_activation() RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'employee_app_activations rows are kept for the audit history'
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.company_id IS DISTINCT FROM OLD.company_id
    OR NEW.part IS DISTINCT FROM OLD.part
    OR NEW.activated_at IS DISTINCT FROM OLD.activated_at
    OR NEW.activated_by_id IS DISTINCT FROM OLD.activated_by_id
    OR NEW.checks IS DISTINCT FROM OLD.checks
    OR NEW.early_access_window_id IS DISTINCT FROM OLD.early_access_window_id
    OR NEW.created_at IS DISTINCT FROM OLD.created_at
    OR OLD.revoked_at IS NOT NULL
  THEN
    RAISE EXCEPTION 'employee_app_activations rows can only be revoked once; activate again instead'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_app_activations_immutable ON employee_app_activations;
CREATE TRIGGER employee_app_activations_immutable
BEFORE UPDATE OR DELETE ON employee_app_activations
FOR EACH ROW
EXECUTE FUNCTION protect_employee_app_activation();

CREATE OR REPLACE FUNCTION reject_admin_override_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'admin_overrides is append-only';
END;
$$;

DROP TRIGGER IF EXISTS admin_overrides_append_only ON admin_overrides;
CREATE TRIGGER admin_overrides_append_only BEFORE UPDATE OR DELETE ON admin_overrides
  FOR EACH ROW EXECUTE FUNCTION reject_admin_override_mutation();

DROP TRIGGER IF EXISTS admin_overrides_no_truncate ON admin_overrides;
CREATE TRIGGER admin_overrides_no_truncate BEFORE TRUNCATE ON admin_overrides
  FOR EACH STATEMENT EXECUTE FUNCTION reject_admin_override_mutation();

CREATE OR REPLACE FUNCTION reject_pay_period_verification_acknowledgement_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'pay_period_verification_acknowledgements is append-only';
END;
$$;

DROP TRIGGER IF EXISTS pay_period_verification_acknowledgements_append_only ON pay_period_verification_acknowledgements;
CREATE TRIGGER pay_period_verification_acknowledgements_append_only BEFORE UPDATE OR DELETE ON pay_period_verification_acknowledgements
  FOR EACH ROW EXECUTE FUNCTION reject_pay_period_verification_acknowledgement_mutation();

DROP TRIGGER IF EXISTS pay_period_verification_acknowledgements_no_truncate ON pay_period_verification_acknowledgements;
CREATE TRIGGER pay_period_verification_acknowledgements_no_truncate BEFORE TRUNCATE ON pay_period_verification_acknowledgements
  FOR EACH STATEMENT EXECUTE FUNCTION reject_pay_period_verification_acknowledgement_mutation();

-- 20261130130000_create_company_module_switches.rb
CREATE OR REPLACE FUNCTION protect_company_module_switch() RETURNS trigger AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Company module switch history must be retained' USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.turned_off_at IS NOT NULL OR NEW.turned_off_at IS NULL
    OR (to_jsonb(NEW) - ARRAY['turned_off_at', 'turned_off_by_id', 'off_reason'])
       IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['turned_off_at', 'turned_off_by_id', 'off_reason'])
  THEN
    RAISE EXCEPTION 'A module activation can only be closed once' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS company_module_switches_close_once ON company_module_switches;
CREATE TRIGGER company_module_switches_close_once BEFORE UPDATE OR DELETE ON company_module_switches
FOR EACH ROW EXECUTE FUNCTION protect_company_module_switch();

DROP TRIGGER IF EXISTS company_module_switches_no_truncate ON company_module_switches;
CREATE TRIGGER company_module_switches_no_truncate BEFORE TRUNCATE ON company_module_switches
FOR EACH STATEMENT EXECUTE FUNCTION protect_company_module_switch();

-- 20261130170000_create_remittance_evidence.rb
CREATE OR REPLACE FUNCTION protect_remittance_evidence_history() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP <> 'UPDATE' THEN
    RAISE EXCEPTION 'Remittance and wage delivery evidence must be retained' USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.superseded_by_id IS NOT NULL OR NEW.superseded_by_id IS NULL OR NEW.superseded_by_id = OLD.id
    OR (to_jsonb(NEW) - ARRAY['superseded_by_id', 'updated_at'])
      IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['superseded_by_id', 'updated_at'])
  THEN
    RAISE EXCEPTION 'Evidence can only be superseded once' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION protect_remittance_application_history() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP <> 'UPDATE' THEN
    RAISE EXCEPTION 'Remittance applications must be retained' USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.state <> 'active' OR NEW.state <> 'released'
    OR (to_jsonb(NEW) - ARRAY['state', 'released_reason', 'released_at', 'released_by_id', 'updated_at'])
      IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['state', 'released_reason', 'released_at', 'released_by_id', 'updated_at'])
  THEN
    RAISE EXCEPTION 'An application can only be released once' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS remittance_settlements_supersede_only ON remittance_settlements;
CREATE TRIGGER remittance_settlements_supersede_only BEFORE UPDATE OR DELETE ON remittance_settlements
FOR EACH ROW EXECUTE FUNCTION protect_remittance_evidence_history();
DROP TRIGGER IF EXISTS remittance_settlements_no_truncate ON remittance_settlements;
CREATE TRIGGER remittance_settlements_no_truncate BEFORE TRUNCATE ON remittance_settlements
FOR EACH STATEMENT EXECUTE FUNCTION protect_remittance_evidence_history();
DROP TRIGGER IF EXISTS wage_delivery_attestations_supersede_only ON wage_delivery_attestations;
CREATE TRIGGER wage_delivery_attestations_supersede_only BEFORE UPDATE OR DELETE ON wage_delivery_attestations
FOR EACH ROW EXECUTE FUNCTION protect_remittance_evidence_history();
DROP TRIGGER IF EXISTS wage_delivery_attestations_no_truncate ON wage_delivery_attestations;
CREATE TRIGGER wage_delivery_attestations_no_truncate BEFORE TRUNCATE ON wage_delivery_attestations
FOR EACH STATEMENT EXECUTE FUNCTION protect_remittance_evidence_history();
DROP TRIGGER IF EXISTS remittance_applications_release_only ON remittance_settlement_applications;
CREATE TRIGGER remittance_applications_release_only BEFORE UPDATE OR DELETE ON remittance_settlement_applications
FOR EACH ROW EXECUTE FUNCTION protect_remittance_application_history();
DROP TRIGGER IF EXISTS remittance_applications_no_truncate ON remittance_settlement_applications;
CREATE TRIGGER remittance_applications_no_truncate BEFORE TRUNCATE ON remittance_settlement_applications
FOR EACH STATEMENT EXECUTE FUNCTION protect_remittance_application_history();

CREATE OR REPLACE FUNCTION protect_employee_hr_task_identity() RETURNS trigger AS $$
BEGIN
  IF (NEW.company_id, NEW.employee_id, NEW.module_switch_id, NEW.task_key, NEW.lifecycle_kind,
      NEW.source_type, NEW.source_id, NEW.source_version)
    IS DISTINCT FROM
     (OLD.company_id, OLD.employee_id, OLD.module_switch_id, OLD.task_key, OLD.lifecycle_kind,
      OLD.source_type, OLD.source_id, OLD.source_version)
  THEN
    RAISE EXCEPTION 'HR task identity is immutable' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_hr_tasks_immutable_identity ON employee_hr_tasks;
CREATE TRIGGER employee_hr_tasks_immutable_identity BEFORE UPDATE ON employee_hr_tasks
FOR EACH ROW EXECUTE FUNCTION protect_employee_hr_task_identity();

CREATE OR REPLACE FUNCTION protect_employee_hr_task_event() RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'HR task history is append-only' USING ERRCODE = 'check_violation';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_hr_task_events_append_only ON employee_hr_task_events;
CREATE TRIGGER employee_hr_task_events_append_only BEFORE UPDATE OR DELETE ON employee_hr_task_events
FOR EACH ROW EXECUTE FUNCTION protect_employee_hr_task_event();

DROP TRIGGER IF EXISTS employee_hr_task_events_no_truncate ON employee_hr_task_events;
CREATE TRIGGER employee_hr_task_events_no_truncate BEFORE TRUNCATE ON employee_hr_task_events
FOR EACH STATEMENT EXECUTE FUNCTION protect_employee_hr_task_event();

CREATE OR REPLACE FUNCTION prevent_new_hire_report_submission_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'Guam new-hire report submissions are immutable';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS new_hire_report_submissions_immutable ON new_hire_report_submissions;
CREATE TRIGGER new_hire_report_submissions_immutable
BEFORE UPDATE OR DELETE ON new_hire_report_submissions
FOR EACH ROW EXECUTE FUNCTION prevent_new_hire_report_submission_mutation();

DROP TRIGGER IF EXISTS new_hire_report_submissions_no_truncate ON new_hire_report_submissions;
CREATE TRIGGER new_hire_report_submissions_no_truncate
BEFORE TRUNCATE ON new_hire_report_submissions
FOR EACH STATEMENT EXECUTE FUNCTION prevent_new_hire_report_submission_mutation();

CREATE OR REPLACE FUNCTION guard_new_hire_report_item_evidence()
RETURNS trigger AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Guam new-hire report items cannot be deleted';
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.result IS NOT NULL AND NEW.result <> 'submitted' THEN
      RAISE EXCEPTION 'A Guam new-hire report item must be submitted before recording an outcome';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.result IS NULL THEN
    IF NEW.result IS NOT NULL AND NEW.result <> 'submitted' THEN
      RAISE EXCEPTION 'A Guam new-hire report item must be submitted before recording an outcome';
    END IF;
    RETURN NEW;
  END IF;

  IF (NEW.id, NEW.company_id, NEW.employee_hr_task_id, NEW.employment_event_id,
      NEW.new_hire_report_submission_id, NEW.first_work_day, NEW.first_compensated_on, NEW.created_at)
     IS DISTINCT FROM
     (OLD.id, OLD.company_id, OLD.employee_hr_task_id, OLD.employment_event_id,
      OLD.new_hire_report_submission_id, OLD.first_work_day, OLD.first_compensated_on, OLD.created_at) THEN
    RAISE EXCEPTION 'Submitted Guam new-hire report evidence is immutable';
  END IF;
  IF NEW.result IS DISTINCT FROM OLD.result AND
     (OLD.result <> 'submitted' OR NEW.result IS NULL OR NEW.result NOT IN ('accepted', 'rejected', 'resubmit')) THEN
    RAISE EXCEPTION 'A Guam new-hire report outcome can only be recorded once';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS new_hire_report_items_guard_evidence ON new_hire_report_submission_items;
CREATE TRIGGER new_hire_report_items_guard_evidence
BEFORE INSERT OR UPDATE OR DELETE ON new_hire_report_submission_items
FOR EACH ROW EXECUTE FUNCTION guard_new_hire_report_item_evidence();

DROP TRIGGER IF EXISTS new_hire_report_items_no_truncate ON new_hire_report_submission_items;
CREATE TRIGGER new_hire_report_items_no_truncate
BEFORE TRUNCATE ON new_hire_report_submission_items
FOR EACH STATEMENT EXECUTE FUNCTION guard_new_hire_report_item_evidence();

CREATE OR REPLACE FUNCTION guard_completed_paper_i9_identity()
RETURNS trigger AS $$
BEGIN
  IF COALESCE(OLD.section1_completed_on, OLD.section2_completed_on, OLD.supplement_b_completed_on, OLD.reverified_on) IS NOT NULL
     AND (NEW.id, NEW.company_id, NEW.employee_id, NEW.employment_event_id, NEW.prior_i9_record_id, NEW.form_choice)
       IS DISTINCT FROM
         (OLD.id, OLD.company_id, OLD.employee_id, OLD.employment_event_id, OLD.prior_i9_record_id, OLD.form_choice) THEN
    RAISE EXCEPTION 'Completed paper I-9 identity cannot change';
  END IF;
  IF (OLD.section1_completed_on IS NOT NULL AND NEW.section1_completed_on IS NULL)
     OR (OLD.section2_completed_on IS NOT NULL AND NEW.section2_completed_on IS NULL)
     OR (OLD.supplement_b_completed_on IS NOT NULL AND NEW.supplement_b_completed_on IS NULL)
     OR (OLD.reverified_on IS NOT NULL AND NEW.reverified_on IS NULL) THEN
    RAISE EXCEPTION 'Recorded paper I-9 completion cannot be cleared';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_i9_records_guard_completed_identity ON employee_i9_records;
CREATE TRIGGER employee_i9_records_guard_completed_identity
BEFORE UPDATE ON employee_i9_records
FOR EACH ROW EXECUTE FUNCTION guard_completed_paper_i9_identity();

-- 20261130140000_create_policies_and_credentials.rb
CREATE OR REPLACE FUNCTION protect_company_policy_retention() RETURNS trigger AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Policies are retained and must be archived instead of deleted' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.company_id IS DISTINCT FROM OLD.company_id THEN
    RAISE EXCEPTION 'Policy company is immutable' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS company_policies_retention ON company_policies;
CREATE TRIGGER company_policies_retention BEFORE UPDATE OR DELETE ON company_policies
FOR EACH ROW EXECUTE FUNCTION protect_company_policy_retention();

DROP TRIGGER IF EXISTS company_policies_no_truncate ON company_policies;
CREATE TRIGGER company_policies_no_truncate BEFORE TRUNCATE ON company_policies
FOR EACH STATEMENT EXECUTE FUNCTION protect_company_policy_retention();

CREATE OR REPLACE FUNCTION protect_company_policy_version_immutability() RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'Published policy versions are immutable and cannot be changed or deleted' USING ERRCODE = 'check_violation';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS company_policy_versions_immutable ON company_policy_versions;
CREATE TRIGGER company_policy_versions_immutable BEFORE UPDATE OR DELETE ON company_policy_versions
FOR EACH ROW EXECUTE FUNCTION protect_company_policy_version_immutability();

DROP TRIGGER IF EXISTS company_policy_versions_no_truncate ON company_policy_versions;
CREATE TRIGGER company_policy_versions_no_truncate BEFORE TRUNCATE ON company_policy_versions
FOR EACH STATEMENT EXECUTE FUNCTION protect_company_policy_version_immutability();

CREATE OR REPLACE FUNCTION protect_policy_acknowledgment_append_only() RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'Policy acknowledgments are append-only and cannot be changed or deleted' USING ERRCODE = 'check_violation';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS policy_acknowledgments_append_only ON policy_acknowledgments;
CREATE TRIGGER policy_acknowledgments_append_only BEFORE UPDATE OR DELETE ON policy_acknowledgments
FOR EACH ROW EXECUTE FUNCTION protect_policy_acknowledgment_append_only();

DROP TRIGGER IF EXISTS policy_acknowledgments_no_truncate ON policy_acknowledgments;
CREATE TRIGGER policy_acknowledgments_no_truncate BEFORE TRUNCATE ON policy_acknowledgments
FOR EACH STATEMENT EXECUTE FUNCTION protect_policy_acknowledgment_append_only();

CREATE OR REPLACE FUNCTION protect_company_credential_type_retention() RETURNS trigger AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Credential types are retained and must be archived instead of deleted' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.company_id IS DISTINCT FROM OLD.company_id THEN
    RAISE EXCEPTION 'Credential type company is immutable' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS company_credential_types_retention ON company_credential_types;
CREATE TRIGGER company_credential_types_retention BEFORE UPDATE OR DELETE ON company_credential_types
FOR EACH ROW EXECUTE FUNCTION protect_company_credential_type_retention();

DROP TRIGGER IF EXISTS company_credential_types_no_truncate ON company_credential_types;
CREATE TRIGGER company_credential_types_no_truncate BEFORE TRUNCATE ON company_credential_types
FOR EACH STATEMENT EXECUTE FUNCTION protect_company_credential_type_retention();

CREATE OR REPLACE FUNCTION protect_employee_credential_history() RETURNS trigger AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Credential history is retained and cannot be deleted' USING ERRCODE = 'check_violation';
  END IF;
  IF (NEW.company_id, NEW.employee_id, NEW.company_credential_type_id, NEW.module_switch_id,
      NEW.issued_on, NEW.expires_on, NEW.identifier_last4, NEW.replaces_credential_id, NEW.recorded_by_id,
      NEW.prior_termination_event_id)
    IS DISTINCT FROM
     (OLD.company_id, OLD.employee_id, OLD.company_credential_type_id, OLD.module_switch_id,
      OLD.issued_on, OLD.expires_on, OLD.identifier_last4, OLD.replaces_credential_id, OLD.recorded_by_id,
      OLD.prior_termination_event_id)
  THEN
    RAISE EXCEPTION 'Credential printed facts and lineage are immutable' USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.client_document_id IS NOT NULL AND NEW.client_document_id IS DISTINCT FROM OLD.client_document_id THEN
    RAISE EXCEPTION 'Linked credential evidence document is immutable once attached' USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.state IN ('replaced', 'inactive') AND NEW.state IS DISTINCT FROM OLD.state THEN
    RAISE EXCEPTION 'Replaced or inactive credentials cannot change state' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_credentials_history_integrity ON employee_credentials;
CREATE TRIGGER employee_credentials_history_integrity BEFORE UPDATE OR DELETE ON employee_credentials
FOR EACH ROW EXECUTE FUNCTION protect_employee_credential_history();

DROP TRIGGER IF EXISTS employee_credentials_no_truncate ON employee_credentials;
CREATE TRIGGER employee_credentials_no_truncate BEFORE TRUNCATE ON employee_credentials
FOR EACH STATEMENT EXECUTE FUNCTION protect_employee_credential_history();

CREATE OR REPLACE FUNCTION validate_employee_credential_prior_termination_event() RETURNS trigger AS $$
BEGIN
  IF NEW.prior_termination_event_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM employee_status_events
    WHERE id = NEW.prior_termination_event_id
      AND employee_id = NEW.employee_id
      AND company_id = NEW.company_id
      AND event_type IS DISTINCT FROM 'terminated'
  ) THEN
    RAISE EXCEPTION 'Credential prior termination event must be a termination event' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_credentials_prior_termination_event_type ON employee_credentials;
CREATE TRIGGER employee_credentials_prior_termination_event_type BEFORE INSERT OR UPDATE ON employee_credentials
FOR EACH ROW EXECUTE FUNCTION validate_employee_credential_prior_termination_event();

-- 20261201040000_create_year_end_box12_classifications.rb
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

CREATE OR REPLACE FUNCTION reject_federal_deposit_second_review_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'federal_deposit_schedule_second_reviews is append-only';
END;
$$;

DROP TRIGGER IF EXISTS federal_deposit_second_reviews_append_only ON federal_deposit_schedule_second_reviews;
CREATE TRIGGER federal_deposit_second_reviews_append_only BEFORE UPDATE OR DELETE ON federal_deposit_schedule_second_reviews
  FOR EACH ROW EXECUTE FUNCTION reject_federal_deposit_second_review_mutation();

DROP TRIGGER IF EXISTS federal_deposit_second_reviews_no_truncate ON federal_deposit_schedule_second_reviews;
CREATE TRIGGER federal_deposit_second_reviews_no_truncate BEFORE TRUNCATE ON federal_deposit_schedule_second_reviews
  FOR EACH STATEMENT EXECUTE FUNCTION reject_federal_deposit_second_review_mutation();

-- 20261202010000_add_w4_election_foundations.rb
CREATE OR REPLACE FUNCTION prevent_employee_w4_election_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'W-4 election history is append-only' USING ERRCODE = 'check_violation';
END;
$$;

DROP TRIGGER IF EXISTS employee_w4_elections_append_only ON employee_w4_elections;
CREATE TRIGGER employee_w4_elections_append_only BEFORE UPDATE OR DELETE ON employee_w4_elections
  FOR EACH ROW EXECUTE FUNCTION prevent_employee_w4_election_mutation();

DROP TRIGGER IF EXISTS employee_w4_elections_no_truncate ON employee_w4_elections;
CREATE TRIGGER employee_w4_elections_no_truncate BEFORE TRUNCATE ON employee_w4_elections
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_employee_w4_election_mutation();

-- 20261202140100_create_employee_signed_form_uploads.rb
CREATE OR REPLACE FUNCTION prevent_employee_signed_form_upload_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'Signed form uploads are append-only and must be retained' USING ERRCODE = 'check_violation';
END;
$$;

DROP TRIGGER IF EXISTS employee_signed_form_uploads_append_only ON employee_signed_form_uploads;
CREATE TRIGGER employee_signed_form_uploads_append_only BEFORE UPDATE OR DELETE ON employee_signed_form_uploads
  FOR EACH ROW EXECUTE FUNCTION prevent_employee_signed_form_upload_mutation();

DROP TRIGGER IF EXISTS employee_signed_form_uploads_no_truncate ON employee_signed_form_uploads;
CREATE TRIGGER employee_signed_form_uploads_no_truncate BEFORE TRUNCATE ON employee_signed_form_uploads
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_employee_signed_form_upload_mutation();

-- 20261202150100_create_w4_review_evidence.rb
CREATE OR REPLACE FUNCTION prevent_w4_evidence_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'W-4 evidence is append-only and must be retained' USING ERRCODE = 'check_violation';
END;
$$;

DROP TRIGGER IF EXISTS w4_ceremony_versions_append_only ON w4_ceremony_versions;
CREATE TRIGGER w4_ceremony_versions_append_only BEFORE UPDATE OR DELETE ON w4_ceremony_versions
  FOR EACH ROW EXECUTE FUNCTION prevent_w4_evidence_mutation();

DROP TRIGGER IF EXISTS w4_ceremony_versions_no_truncate ON w4_ceremony_versions;
CREATE TRIGGER w4_ceremony_versions_no_truncate BEFORE TRUNCATE ON w4_ceremony_versions
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_w4_evidence_mutation();

DROP TRIGGER IF EXISTS employee_w4_signatures_append_only ON employee_w4_signatures;
CREATE TRIGGER employee_w4_signatures_append_only BEFORE UPDATE OR DELETE ON employee_w4_signatures
  FOR EACH ROW EXECUTE FUNCTION prevent_w4_evidence_mutation();

DROP TRIGGER IF EXISTS employee_w4_signatures_no_truncate ON employee_w4_signatures;
CREATE TRIGGER employee_w4_signatures_no_truncate BEFORE TRUNCATE ON employee_w4_signatures
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_w4_evidence_mutation();

DROP TRIGGER IF EXISTS employee_tax_id_history_append_only ON employee_tax_id_history;
CREATE TRIGGER employee_tax_id_history_append_only BEFORE UPDATE OR DELETE ON employee_tax_id_history
  FOR EACH ROW EXECUTE FUNCTION prevent_w4_evidence_mutation();

DROP TRIGGER IF EXISTS employee_tax_id_history_no_truncate ON employee_tax_id_history;
CREATE TRIGGER employee_tax_id_history_no_truncate BEFORE TRUNCATE ON employee_tax_id_history
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_w4_evidence_mutation();

-- 20261202170000_create_employee_w4_drafts.rb
-- A W-4 draft is editable, but survives neither link closure nor reassignment.
CREATE OR REPLACE FUNCTION discard_ended_employee_w4_draft() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.status = 'active' AND (NEW.status <> 'active' OR OLD.user_id IS DISTINCT FROM NEW.user_id) THEN
    DELETE FROM employee_w4_drafts
    WHERE employee_account_link_id = OLD.id AND company_id = OLD.company_id;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS employee_account_links_discard_w4_draft ON employee_account_links;
CREATE TRIGGER employee_account_links_discard_w4_draft
  AFTER UPDATE OF status, user_id ON employee_account_links
  FOR EACH ROW
  EXECUTE FUNCTION discard_ended_employee_w4_draft();

-- 20261202180100_create_digital_w9_tables.rb
CREATE OR REPLACE FUNCTION prevent_w9_evidence_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'W-9 evidence is append-only and must be retained' USING ERRCODE = 'check_violation';
END;
$$;

DROP TRIGGER IF EXISTS w9_ceremony_versions_append_only ON w9_ceremony_versions;
CREATE TRIGGER w9_ceremony_versions_append_only BEFORE UPDATE OR DELETE ON w9_ceremony_versions
  FOR EACH ROW EXECUTE FUNCTION prevent_w9_evidence_mutation();

DROP TRIGGER IF EXISTS w9_ceremony_versions_no_truncate ON w9_ceremony_versions;
CREATE TRIGGER w9_ceremony_versions_no_truncate BEFORE TRUNCATE ON w9_ceremony_versions
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_w9_evidence_mutation();

DROP TRIGGER IF EXISTS employee_w9_submissions_append_only ON employee_w9_submissions;
CREATE TRIGGER employee_w9_submissions_append_only BEFORE UPDATE OR DELETE ON employee_w9_submissions
  FOR EACH ROW EXECUTE FUNCTION prevent_w9_evidence_mutation();

DROP TRIGGER IF EXISTS employee_w9_submissions_no_truncate ON employee_w9_submissions;
CREATE TRIGGER employee_w9_submissions_no_truncate BEFORE TRUNCATE ON employee_w9_submissions
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_w9_evidence_mutation();

-- 20261203100000_create_employee_withholding_letters.rb
DROP TRIGGER IF EXISTS employee_withholding_letters_append_only ON employee_withholding_letters;
CREATE TRIGGER employee_withholding_letters_append_only BEFORE UPDATE OR DELETE ON employee_withholding_letters
  FOR EACH ROW EXECUTE FUNCTION prevent_w4_evidence_mutation();

DROP TRIGGER IF EXISTS employee_withholding_letters_no_truncate ON employee_withholding_letters;
CREATE TRIGGER employee_withholding_letters_no_truncate BEFORE TRUNCATE ON employee_withholding_letters
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_w4_evidence_mutation();

CREATE OR REPLACE FUNCTION validate_w4_agency_election() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  letter employee_withholding_letters%ROWTYPE;
BEGIN
  IF NEW.employee_withholding_letter_id IS NULL THEN RETURN NEW; END IF;
  SELECT * INTO letter FROM employee_withholding_letters
  WHERE id = NEW.employee_withholding_letter_id
    AND company_id = NEW.company_id AND employee_id = NEW.employee_id;
  IF FOUND AND (
    letter.outcome <> 'election_appended' OR
    (letter.letter_type = 'release') IS DISTINCT FROM (NEW.source = 'agency_release') OR
    NEW.receipt_method IS DISTINCT FROM 'agency_letter' OR
    NEW.received_on IS DISTINCT FROM letter.received_on OR NEW.effective_on IS DISTINCT FROM letter.effective_on
  ) THEN
    RAISE EXCEPTION 'Agency W-4 election does not match its letter' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS w4_agency_election_matches_letter ON employee_w4_elections;
CREATE TRIGGER w4_agency_election_matches_letter BEFORE INSERT ON employee_w4_elections
  FOR EACH ROW
  EXECUTE FUNCTION validate_w4_agency_election();

-- 20261203200100_create_w4_assisted_signing_tables.rb
CREATE OR REPLACE FUNCTION protect_employee_w4_assisted_session_lifecycle() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'Assisted W-4 sessions are retained for audit history and cannot be deleted'
      USING ERRCODE = 'check_violation';
  END IF;

  IF (NEW.id, NEW.company_id, NEW.employee_id, NEW.form_kind, NEW.form_year,
      NEW.assisted_by_user_id, NEW.assisted_by_role, NEW.launch_grant_digest,
      NEW.launch_grant_expires_at, NEW.assisted_id_type, NEW.assisted_id_attested_at,
      NEW.manager_step_up_at, NEW.manager_auth_level, NEW.manager_session_ref_sha256,
      NEW.device_ip_address, NEW.device_user_agent, NEW.started_at, NEW.expires_at, NEW.created_at)
     IS DISTINCT FROM
     (OLD.id, OLD.company_id, OLD.employee_id, OLD.form_kind, OLD.form_year,
      OLD.assisted_by_user_id, OLD.assisted_by_role, OLD.launch_grant_digest,
      OLD.launch_grant_expires_at, OLD.assisted_id_type, OLD.assisted_id_attested_at,
      OLD.manager_step_up_at, OLD.manager_auth_level, OLD.manager_session_ref_sha256,
      OLD.device_ip_address, OLD.device_user_agent, OLD.started_at, OLD.expires_at, OLD.created_at) THEN
    RAISE EXCEPTION 'Assisted W-4 session launch and attestation facts are immutable'
      USING ERRCODE = 'check_violation';
  END IF;

  IF OLD.status IN ('completed', 'cancelled', 'expired', 'replaced') THEN
    RAISE EXCEPTION 'Completed or ended assisted W-4 sessions are immutable'
      USING ERRCODE = 'check_violation';
  END IF;

  IF OLD.status = 'active' AND (
    NEW.status = 'pending_handoff'
    OR NEW.launch_grant_redeemed_at IS DISTINCT FROM OLD.launch_grant_redeemed_at
    OR NEW.handoff_locked_at IS DISTINCT FROM OLD.handoff_locked_at
    OR NEW.session_token_digest IS DISTINCT FROM OLD.session_token_digest
    OR (OLD.acknowledged_at IS NOT NULL AND NEW.acknowledged_at IS DISTINCT FROM OLD.acknowledged_at)
  ) THEN
    RAISE EXCEPTION 'Active assisted W-4 session handoff credentials cannot revert or change'
      USING ERRCODE = 'check_violation';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS employee_w4_assisted_sessions_lifecycle ON employee_w4_assisted_sessions;
CREATE TRIGGER employee_w4_assisted_sessions_lifecycle
  BEFORE UPDATE OR DELETE ON employee_w4_assisted_sessions
  FOR EACH ROW EXECUTE FUNCTION protect_employee_w4_assisted_session_lifecycle();

DROP TRIGGER IF EXISTS employee_w4_assisted_sessions_no_truncate ON employee_w4_assisted_sessions;
CREATE TRIGGER employee_w4_assisted_sessions_no_truncate
  BEFORE TRUNCATE ON employee_w4_assisted_sessions
  FOR EACH STATEMENT EXECUTE FUNCTION protect_employee_w4_assisted_session_lifecycle();

CREATE OR REPLACE FUNCTION validate_w4_assisted_signature() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  sess employee_w4_assisted_sessions%ROWTYPE;
BEGIN
  IF NEW.signing_mode <> 'assisted_in_person' THEN
    RETURN NEW;
  END IF;

  SELECT * INTO sess FROM employee_w4_assisted_sessions
  WHERE id = NEW.assisted_session_id
    AND company_id = NEW.company_id
    AND employee_id = NEW.employee_id;

  IF FOUND AND (
    sess.status IS DISTINCT FROM 'completed'
    OR sess.end_reason IS DISTINCT FROM 'signed'
    OR sess.form_year IS DISTINCT FROM NEW.form_year
    OR sess.assisted_by_user_id IS DISTINCT FROM NEW.assisted_by_user_id
    OR sess.assisted_by_role IS DISTINCT FROM NEW.assisted_by_role
    OR sess.assisted_id_type IS DISTINCT FROM NEW.assisted_id_type
    OR sess.assisted_id_attested_at IS DISTINCT FROM NEW.assisted_id_attested_at
    OR sess.handoff_locked_at IS DISTINCT FROM NEW.assisted_handoff_at
    OR sess.reviewed_payload_sha256 IS DISTINCT FROM NEW.payload_sha256
    OR sess.session_token_digest IS DISTINCT FROM NEW.session_ref_sha256
  ) THEN
    RAISE EXCEPTION 'Assisted W-4 signature does not match its completed session evidence'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS w4_assisted_signature_matches_session ON employee_w4_signatures;
CREATE TRIGGER w4_assisted_signature_matches_session
  BEFORE INSERT ON employee_w4_signatures
  FOR EACH ROW EXECUTE FUNCTION validate_w4_assisted_signature();

-- 20261203220200_validate_check_reconciliation_event_inserts.rb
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

-- 20261203230100_create_payroll_bridge_overlap_decisions.rb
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

-- 20261205150000_create_payroll_run_receipts.rb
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

-- 20261205160100_validate_payroll_filing_event_idempotency_binding.rb
CREATE OR REPLACE FUNCTION protect_payroll_filing_records_lineage() RETURNS trigger AS $$
DECLARE
  doc_archived_at timestamp without time zone;
  doc_scan_status character varying;
  parent_row payroll_filing_records%ROWTYPE;
  parent_found boolean := false;
  latest_amendment payroll_filing_records%ROWTYPE;
  ref_key text;
  ref_filed_on date;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF EXISTS (
      SELECT 1 FROM payroll_filing_records child
      WHERE child.company_id = OLD.company_id
        AND child.filing_kind = 'amendment'
        AND child.supersedes_filing_record_id = OLD.id
    ) THEN
      IF NEW.superseded_at IS NOT NULL AND OLD.superseded_at IS NULL THEN
        RAISE EXCEPTION 'Filing record cannot be superseded once an amendment exists';
      END IF;
      IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status IN ('needs_correction', 'submitted') THEN
        RAISE EXCEPTION 'Filing record with an amendment cannot transition from % to %', OLD.status, NEW.status;
      END IF;
    END IF;

    IF EXISTS (
      SELECT 1 FROM payroll_filing_records child
      WHERE child.company_id = OLD.company_id
        AND child.supersedes_filing_record_id = OLD.id
    ) AND (
      NEW.company_id IS DISTINCT FROM OLD.company_id
      OR NEW.filing_type IS DISTINCT FROM OLD.filing_type
      OR NEW.tax_year IS DISTINCT FROM OLD.tax_year
      OR NEW.quarter IS DISTINCT FROM OLD.quarter
      OR NEW.agency IS DISTINCT FROM OLD.agency
      OR NEW.filing_kind IS DISTINCT FROM OLD.filing_kind
      OR NEW.sequence_number IS DISTINCT FROM OLD.sequence_number
    ) THEN
      RAISE EXCEPTION 'Filing record identity cannot change once referenced by a replacement or amendment'
        USING ERRCODE = 'check_violation';
    END IF;

    IF OLD.lineage_preserved = false AND NEW.lineage_preserved = false THEN
      IF NEW.id IS DISTINCT FROM OLD.id
        OR (
          NEW.company_id IS DISTINCT FROM OLD.company_id
          AND (
            OLD.external_original_document_id IS NOT NULL
            OR OLD.supersedes_filing_record_id IS NOT NULL
            OR OLD.filing_kind = 'amendment'
          )
        )
        OR NEW.filing_kind IS DISTINCT FROM OLD.filing_kind
        OR NEW.sequence_number IS DISTINCT FROM OLD.sequence_number
        OR NEW.amendment_track IS DISTINCT FROM OLD.amendment_track
        OR NEW.supersedes_filing_record_id IS DISTINCT FROM OLD.supersedes_filing_record_id
        OR NEW.effective_baseline_filing_record_id IS DISTINCT FROM OLD.effective_baseline_filing_record_id
        OR NEW.correction_group_id IS DISTINCT FROM OLD.correction_group_id
        OR NEW.external_original_reference IS DISTINCT FROM OLD.external_original_reference
        OR NEW.external_original_document_id IS DISTINCT FROM OLD.external_original_document_id THEN
        RAISE EXCEPTION 'Filing lineage and external original evidence are immutable on update'
          USING ERRCODE = 'check_violation';
      END IF;
      IF OLD.superseded_at IS NOT NULL OR NEW.superseded_at IS NOT NULL THEN
        RAISE EXCEPTION 'Superseded filing records must preserve lineage';
      END IF;
      RETURN NEW;
    END IF;

    IF OLD.lineage_preserved = true AND NEW.lineage_preserved = false THEN
      RAISE EXCEPTION 'Preserved filing lineage flag cannot be cleared';
    END IF;

    IF NEW.id IS DISTINCT FROM OLD.id
      OR NEW.company_id IS DISTINCT FROM OLD.company_id
      OR NEW.filing_type IS DISTINCT FROM OLD.filing_type
      OR NEW.tax_year IS DISTINCT FROM OLD.tax_year
      OR NEW.quarter IS DISTINCT FROM OLD.quarter
      OR NEW.agency IS DISTINCT FROM OLD.agency
      OR NEW.filing_kind IS DISTINCT FROM OLD.filing_kind
      OR NEW.sequence_number IS DISTINCT FROM OLD.sequence_number
      OR NEW.amendment_track IS DISTINCT FROM OLD.amendment_track
      OR NEW.supersedes_filing_record_id IS DISTINCT FROM OLD.supersedes_filing_record_id
      OR NEW.effective_baseline_filing_record_id IS DISTINCT FROM OLD.effective_baseline_filing_record_id
      OR NEW.correction_group_id IS DISTINCT FROM OLD.correction_group_id
      OR NEW.submitted_at IS DISTINCT FROM OLD.submitted_at
      OR NEW.confirmation_number IS DISTINCT FROM OLD.confirmation_number
      OR NEW.source_snapshot IS DISTINCT FROM OLD.source_snapshot
      OR NEW.source_fingerprint IS DISTINCT FROM OLD.source_fingerprint
      OR NEW.external_original_reference IS DISTINCT FROM OLD.external_original_reference
      OR NEW.external_original_document_id IS DISTINCT FROM OLD.external_original_document_id
      OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
      RAISE EXCEPTION 'Preserved filing submission evidence is immutable';
    END IF;

    IF OLD.superseded_at IS NOT NULL THEN
      RAISE EXCEPTION 'Superseded filing records are immutable';
    END IF;

    IF NEW.superseded_at IS NOT NULL THEN
      IF OLD.filing_kind <> 'original'
        OR OLD.status NOT IN ('rejected', 'accepted_with_errors', 'needs_correction')
        OR NEW.status IS DISTINCT FROM OLD.status
        OR NEW.resolved_at IS DISTINCT FROM OLD.resolved_at
        OR NEW.lineage_preserved <> true THEN
        RAISE EXCEPTION 'Filing record cannot be superseded in its current state';
      END IF;
      RETURN NEW;
    END IF;

    IF NEW.status IS DISTINCT FROM OLD.status THEN
      IF OLD.status = 'submitted' AND NEW.status IN ('accepted', 'accepted_with_errors', 'rejected') THEN
        RETURN NEW;
      ELSIF OLD.status IN ('accepted', 'accepted_with_errors')
        AND NEW.status = 'needs_correction'
        AND NEW.resolved_at IS NOT DISTINCT FROM OLD.resolved_at THEN
        RETURN NEW;
      ELSE
        RAISE EXCEPTION 'Invalid status transition for preserved filing record from % to %', OLD.status, NEW.status;
      END IF;
    END IF;

    IF NEW.resolved_at IS DISTINCT FROM OLD.resolved_at THEN
      RAISE EXCEPTION 'Preserved filing resolution timestamp can only change on outcome transition';
    END IF;

    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.external_original_reference IS NOT NULL THEN
      IF COALESCE(jsonb_typeof(NEW.external_original_reference), '') <> 'object' THEN
        RAISE EXCEPTION 'External original reference must be a JSON object'
          USING ERRCODE = 'check_violation';
      END IF;

      FOR ref_key IN SELECT jsonb_object_keys(NEW.external_original_reference) LOOP
        IF lower(ref_key) IN ('document_id', 'client_document_id', 'external_original_document_id')
          OR lower(ref_key) LIKE '%document_id' THEN
          RAISE EXCEPTION 'External original reference cannot contain document ID keys'
            USING ERRCODE = 'check_violation';
        END IF;
        IF ref_key NOT IN ('provider_label', 'confirmation_number', 'original_filed_on', 'original_medium', 'efile_required_for_original', 'notes') THEN
          RAISE EXCEPTION 'External original reference contains unsupported key: %', ref_key
            USING ERRCODE = 'check_violation';
        END IF;
      END LOOP;

      IF COALESCE(jsonb_typeof(NEW.external_original_reference -> 'provider_label'), '') <> 'string'
        OR btrim(COALESCE(NEW.external_original_reference ->> 'provider_label', ''), E' \t\n\r\f\x0B\u00A0') = '' THEN
        RAISE EXCEPTION 'External original provider_label must be a non-blank string'
          USING ERRCODE = 'check_violation';
      END IF;

      IF COALESCE(jsonb_typeof(NEW.external_original_reference -> 'confirmation_number'), '') <> 'string'
        OR btrim(COALESCE(NEW.external_original_reference ->> 'confirmation_number', ''), E' \t\n\r\f\x0B\u00A0') = '' THEN
        RAISE EXCEPTION 'External original confirmation_number must be a non-blank string'
          USING ERRCODE = 'check_violation';
      END IF;

      IF COALESCE(jsonb_typeof(NEW.external_original_reference -> 'original_filed_on'), '') <> 'string'
        OR COALESCE(NEW.external_original_reference ->> 'original_filed_on', '') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
        RAISE EXCEPTION 'External original original_filed_on must be a valid YYYY-MM-DD date string'
          USING ERRCODE = 'check_violation';
      END IF;

      BEGIN
        ref_filed_on := (NEW.external_original_reference ->> 'original_filed_on')::date;
      EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'External original original_filed_on must be a valid calendar date'
          USING ERRCODE = 'check_violation';
      END;

      IF ref_filed_on > (CURRENT_TIMESTAMP AT TIME ZONE 'Pacific/Guam')::date THEN
        RAISE EXCEPTION 'External original original_filed_on cannot be in the future'
          USING ERRCODE = 'check_violation';
      END IF;

      IF (NEW.external_original_reference ? 'original_medium') THEN
        IF COALESCE(jsonb_typeof(NEW.external_original_reference -> 'original_medium'), '') <> 'null'
          AND (
            COALESCE(jsonb_typeof(NEW.external_original_reference -> 'original_medium'), '') <> 'string'
            OR COALESCE(NEW.external_original_reference ->> 'original_medium', '') NOT IN ('electronic', 'paper')
          ) THEN
          RAISE EXCEPTION 'External original original_medium must be electronic or paper'
            USING ERRCODE = 'check_violation';
        END IF;
      END IF;

      IF (NEW.external_original_reference ? 'efile_required_for_original') THEN
        IF COALESCE(jsonb_typeof(NEW.external_original_reference -> 'efile_required_for_original'), '') NOT IN ('boolean', 'null') THEN
          RAISE EXCEPTION 'External original efile_required_for_original must be a boolean'
            USING ERRCODE = 'check_violation';
        END IF;
      END IF;

      IF (NEW.external_original_reference ? 'notes') THEN
        IF COALESCE(jsonb_typeof(NEW.external_original_reference -> 'notes'), '') NOT IN ('string', 'null') THEN
          RAISE EXCEPTION 'External original notes must be a string or null'
            USING ERRCODE = 'check_violation';
        END IF;
      END IF;
    END IF;

    -- Every insert, original or amendment, takes the company filing-evidence
    -- advisory lock after the company and parent rows and before any
    -- client_documents lock. This matches PayrollFilingEvidenceRecorder's
    -- Company -> PayrollFilingRecord -> advisory(company) -> ClientDocument
    -- order, so a raw insert holds advisory(company) before a same-identity
    -- recorder can reach the unique index, and writers on different chains
    -- that share documents serialize instead of deadlocking. The recorder's
    -- Organization and CompanyModuleSwitch tiers sit above Company and are
    -- never read by these triggers, so omitting them adds no reverse edge.
    PERFORM 1 FROM companies WHERE id = NEW.company_id FOR KEY SHARE;

    IF NEW.supersedes_filing_record_id IS NOT NULL THEN
      SELECT * INTO parent_row
      FROM payroll_filing_records
      WHERE id = NEW.supersedes_filing_record_id
        AND company_id = NEW.company_id
      FOR SHARE;
      parent_found := FOUND;
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('payroll_filing_evidence:' || NEW.company_id::text));

    IF NEW.external_original_document_id IS NOT NULL THEN
      SELECT archived_at, scan_status INTO doc_archived_at, doc_scan_status
      FROM client_documents
      WHERE id = NEW.external_original_document_id
        AND company_id = NEW.company_id
      FOR SHARE;
      IF FOUND AND doc_archived_at IS NOT NULL THEN
        RAISE EXCEPTION 'External original evidence document must be active and unarchived'
          USING ERRCODE = 'check_violation';
      END IF;
      IF FOUND AND doc_scan_status IN ('infected', 'error', 'pending') THEN
        RAISE EXCEPTION 'External original evidence document is blocked by safety scan status'
          USING ERRCODE = 'check_violation';
      END IF;
    END IF;

    IF NEW.filing_kind = 'original'
      AND NEW.supersedes_filing_record_id IS NOT NULL
      AND parent_found THEN
      IF parent_row.filing_kind <> 'original'
        OR parent_row.filing_type <> NEW.filing_type
        OR parent_row.tax_year <> NEW.tax_year
        OR parent_row.quarter IS DISTINCT FROM NEW.quarter
        OR parent_row.agency <> NEW.agency
        OR parent_row.sequence_number >= NEW.sequence_number THEN
        RAISE EXCEPTION 'Replacement original must supersede an earlier original for the same filing identity'
          USING ERRCODE = 'check_violation';
      END IF;
    END IF;

    IF NEW.filing_kind = 'amendment' THEN
      SELECT * INTO latest_amendment
      FROM payroll_filing_records
      WHERE company_id = NEW.company_id
        AND filing_type = NEW.filing_type
        AND tax_year = NEW.tax_year
        AND quarter IS NOT DISTINCT FROM NEW.quarter
        AND agency = NEW.agency
        AND filing_kind = 'amendment'
        AND amendment_track = NEW.amendment_track
      ORDER BY sequence_number DESC, id DESC
      LIMIT 1;

      IF FOUND THEN
        IF NEW.supersedes_filing_record_id IS DISTINCT FROM latest_amendment.id THEN
          RAISE EXCEPTION 'Amendment must supersede the latest amendment in the chain'
            USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.sequence_number <= latest_amendment.sequence_number THEN
          RAISE EXCEPTION 'Amendment sequence number must increase monotonically'
            USING ERRCODE = 'check_violation';
        END IF;
        IF latest_amendment.status NOT IN ('accepted', 'accepted_with_errors', 'needs_correction', 'rejected') THEN
          RAISE EXCEPTION 'Prior amendment must have an agency outcome before adding another amendment'
            USING ERRCODE = 'check_violation';
        END IF;
        IF latest_amendment.status = 'rejected' THEN
          IF NEW.effective_baseline_filing_record_id IS DISTINCT FROM latest_amendment.effective_baseline_filing_record_id THEN
            RAISE EXCEPTION 'Retried amendment must preserve the prior effective baseline'
              USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.correction_group_id IS DISTINCT FROM latest_amendment.correction_group_id THEN
            RAISE EXCEPTION 'Retried amendment must preserve correction_group_id unchanged'
              USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.external_original_reference IS DISTINCT FROM latest_amendment.external_original_reference THEN
            RAISE EXCEPTION 'Retried amendment must preserve external_original_reference unchanged'
              USING ERRCODE = 'check_violation';
          END IF;
          IF NEW.external_original_document_id IS DISTINCT FROM latest_amendment.external_original_document_id THEN
            RAISE EXCEPTION 'Retried amendment must preserve external_original_document_id unchanged'
              USING ERRCODE = 'check_violation';
          END IF;
        ELSE
          IF NEW.effective_baseline_filing_record_id IS DISTINCT FROM latest_amendment.id THEN
            RAISE EXCEPTION 'Amendment effective baseline must reference the latest accepted amendment'
              USING ERRCODE = 'check_violation';
          END IF;
          IF latest_amendment.external_original_reference IS NOT NULL THEN
            IF NEW.external_original_reference IS DISTINCT FROM latest_amendment.external_original_reference THEN
              RAISE EXCEPTION 'Amendment in an external-original chain must preserve external_original_reference unchanged'
                USING ERRCODE = 'check_violation';
            END IF;
          ELSE
            IF NEW.external_original_reference IS NOT NULL OR NEW.external_original_document_id IS NOT NULL THEN
              RAISE EXCEPTION 'External original references are only allowed on external-original amendment chains'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;
        END IF;
      ELSE
        IF NEW.supersedes_filing_record_id IS NOT NULL THEN
          IF parent_found THEN
            IF parent_row.filing_type <> NEW.filing_type
              OR parent_row.tax_year <> NEW.tax_year
              OR parent_row.quarter IS DISTINCT FROM NEW.quarter
              OR (
                parent_row.agency <> NEW.agency
                AND NOT (
                  NEW.filing_type = 'w2_gu_w3_ss'
                  AND NEW.tax_year < 2026
                  AND parent_row.agency = 'legacy'
                  AND NEW.agency IN ('ssa', 'drt')
                )
              )
              OR (parent_row.filing_kind = 'amendment' AND (parent_row.amendment_track <> NEW.amendment_track OR parent_row.sequence_number >= NEW.sequence_number)) THEN
              RAISE EXCEPTION 'Amendment must supersede a filing record for the same filing period and type'
                USING ERRCODE = 'check_violation';
            END IF;
            IF parent_row.filing_kind <> 'original'
              OR parent_row.superseded_at IS NOT NULL
              OR parent_row.status NOT IN ('accepted', 'accepted_with_errors', 'needs_correction') THEN
              RAISE EXCEPTION 'First amendment must supersede an active accepted original filing'
                USING ERRCODE = 'check_violation';
            END IF;
            IF NEW.effective_baseline_filing_record_id IS DISTINCT FROM parent_row.id THEN
              RAISE EXCEPTION 'First amendment effective baseline must reference its original filing'
                USING ERRCODE = 'check_violation';
            END IF;
            IF NEW.external_original_reference IS NOT NULL OR NEW.external_original_document_id IS NOT NULL THEN
              RAISE EXCEPTION 'External original references are only allowed on external-original amendment chains'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;
        ELSE
          IF NEW.effective_baseline_filing_record_id IS NOT NULL THEN
            RAISE EXCEPTION 'First external-original amendment cannot set effective_baseline_filing_record_id'
              USING ERRCODE = 'check_violation';
          END IF;
          IF (NEW.external_original_reference IS NOT NULL OR NEW.external_original_document_id IS NOT NULL)
            AND EXISTS (
              SELECT 1
              FROM payroll_filing_records
              WHERE company_id = NEW.company_id
                AND filing_kind = 'original'
                AND filing_type = NEW.filing_type
                AND tax_year = NEW.tax_year
                AND quarter IS NOT DISTINCT FROM NEW.quarter
                AND (
                  agency = NEW.agency
                  OR (
                    NEW.filing_type = 'w2_gu_w3_ss'
                    AND NEW.tax_year < 2026
                    AND NEW.agency IN ('ssa', 'drt')
                    AND agency = 'legacy'
                  )
                )
            ) THEN
            RAISE EXCEPTION 'External original references are only allowed when no in-app original exists for this filing'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;
        IF NEW.sequence_number <> 1 THEN
          RAISE EXCEPTION 'First amendment in a chain must use sequence_number 1'
            USING ERRCODE = 'check_violation';
        END IF;
      END IF;
    END IF;

    RETURN NEW;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION protect_payroll_filing_events_document() RETURNS trigger AS $$
DECLARE
  doc_archived_at timestamp without time zone;
  doc_scan_status character varying;
BEGIN
  IF NEW.evidence_document_id IS NOT NULL THEN
    -- Same Company -> PayrollFilingRecord -> advisory(company) ->
    -- ClientDocument order as protect_payroll_filing_records_lineage() and
    -- PayrollFilingEvidenceRecorder. FOR NO KEY UPDATE matches the recorder's
    -- filing row lock, so a same-filing recorder or second event writer waits
    -- on the filing row before advisory(company). A shared row lock would let
    -- the waiter block this transaction's later UPDATE of the filing record
    -- while it waits on advisory(company), which deadlocks.
    PERFORM 1 FROM companies WHERE id = NEW.company_id FOR KEY SHARE;
    PERFORM 1 FROM payroll_filing_records
    WHERE id = NEW.payroll_filing_record_id
      AND company_id = NEW.company_id
    FOR NO KEY UPDATE;
    PERFORM pg_advisory_xact_lock(hashtext('payroll_filing_evidence:' || NEW.company_id::text));
    SELECT archived_at, scan_status INTO doc_archived_at, doc_scan_status
    FROM client_documents
    WHERE id = NEW.evidence_document_id
      AND company_id = NEW.company_id
    FOR SHARE;
    IF FOUND AND doc_archived_at IS NOT NULL THEN
      RAISE EXCEPTION 'Filing evidence document must be active and unarchived'
        USING ERRCODE = 'check_violation';
    END IF;
    IF FOUND AND doc_scan_status IN ('infected', 'error', 'pending') THEN
      RAISE EXCEPTION 'Filing evidence document is blocked by safety scan status'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS payroll_filing_events_document_guard ON payroll_filing_events;
CREATE TRIGGER payroll_filing_events_document_guard BEFORE INSERT ON payroll_filing_events
  FOR EACH ROW EXECUTE FUNCTION protect_payroll_filing_events_document();

-- 20261205170000_create_agency_notices.rb
CREATE OR REPLACE FUNCTION prevent_agency_notice_event_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'agency_notice_events are append-only'
    USING ERRCODE = 'check_violation';
END;
$$;

DROP TRIGGER IF EXISTS agency_notice_events_append_only ON agency_notice_events;
CREATE TRIGGER agency_notice_events_append_only
  BEFORE UPDATE OR DELETE ON agency_notice_events
  FOR EACH ROW EXECUTE FUNCTION prevent_agency_notice_event_mutation();

DROP TRIGGER IF EXISTS agency_notice_events_no_truncate ON agency_notice_events;
CREATE TRIGGER agency_notice_events_no_truncate
  BEFORE TRUNCATE ON agency_notice_events
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_agency_notice_event_mutation();

CREATE OR REPLACE FUNCTION validate_agency_notice_event_document() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  doc_archived_at timestamp without time zone;
  doc_scan_status varchar;
  doc_evidence_retained boolean;
BEGIN
  IF NEW.event_type NOT IN ('document_attached', 'document_unlinked') THEN
    IF NEW.client_document_id IS NOT NULL THEN
      RAISE EXCEPTION 'Only document_attached and document_unlinked agency notice events may reference a client document'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.client_document_id IS NULL THEN
    RAISE EXCEPTION 'Agency notice document proof events require a client_document_id'
      USING ERRCODE = 'check_violation';
  END IF;

  PERFORM 1 FROM companies WHERE id = NEW.company_id FOR KEY SHARE;

  IF NEW.event_type = 'document_unlinked' THEN
    PERFORM 1
    FROM client_documents
    WHERE id = NEW.client_document_id
      AND company_id = NEW.company_id
    FOR SHARE;

    IF NOT EXISTS (
      SELECT 1
      FROM agency_notice_events e
      WHERE e.company_id = NEW.company_id
        AND e.agency_notice_id = NEW.agency_notice_id
        AND e.client_document_id = NEW.client_document_id
        AND e.event_type = 'document_attached'
    ) THEN
      RAISE EXCEPTION 'Agency notice unlink event requires a prior document_attached event for the same notice and document'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  END IF;

  SELECT archived_at, scan_status, evidence_retained
  INTO doc_archived_at, doc_scan_status, doc_evidence_retained
  FROM client_documents
  WHERE id = NEW.client_document_id
    AND company_id = NEW.company_id
  FOR UPDATE;

  IF FOUND THEN
    IF doc_archived_at IS NOT NULL THEN
      RAISE EXCEPTION 'Agency notice proof event document must be active and unarchived'
        USING ERRCODE = 'check_violation';
    END IF;
    IF doc_scan_status IN ('infected', 'error', 'pending') THEN
      RAISE EXCEPTION 'Agency notice proof event document cannot use a file with blocked scan status'
        USING ERRCODE = 'check_violation';
    END IF;
    IF doc_evidence_retained IS DISTINCT FROM true THEN
      UPDATE client_documents
      SET evidence_retained = true
      WHERE id = NEW.client_document_id
        AND company_id = NEW.company_id
        AND evidence_retained = false;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS agency_notice_events_validate_document ON agency_notice_events;
CREATE TRIGGER agency_notice_events_validate_document
  BEFORE INSERT ON agency_notice_events
  FOR EACH ROW EXECUTE FUNCTION validate_agency_notice_event_document();

CREATE OR REPLACE FUNCTION validate_agency_notice_document_active() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  doc_archived_at timestamp without time zone;
  doc_scan_status varchar;
  doc_evidence_retained boolean;
BEGIN
  PERFORM 1 FROM companies WHERE id = NEW.company_id FOR KEY SHARE;
  SELECT archived_at, scan_status, evidence_retained
  INTO doc_archived_at, doc_scan_status, doc_evidence_retained
  FROM client_documents
  WHERE id = NEW.client_document_id
    AND company_id = NEW.company_id
  FOR UPDATE;

  IF FOUND THEN
    IF doc_archived_at IS NOT NULL THEN
      RAISE EXCEPTION 'Agency notice document must be active and unarchived'
        USING ERRCODE = 'check_violation';
    END IF;
    IF doc_scan_status IN ('infected', 'error', 'pending') THEN
      RAISE EXCEPTION 'Agency notice document cannot use a file with blocked scan status'
        USING ERRCODE = 'check_violation';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM agency_notice_events e
      WHERE e.id = NEW.attached_event_id
        AND e.company_id = NEW.company_id
        AND e.agency_notice_id = NEW.agency_notice_id
        AND e.client_document_id = NEW.client_document_id
        AND e.event_type = 'document_attached'
    ) THEN
      RAISE EXCEPTION 'Agency notice document link requires a matching document_attached event'
        USING ERRCODE = 'check_violation';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM agency_notice_events u
      WHERE u.company_id = NEW.company_id
        AND u.agency_notice_id = NEW.agency_notice_id
        AND u.client_document_id = NEW.client_document_id
        AND u.event_type = 'document_unlinked'
        AND u.id > NEW.attached_event_id
    ) THEN
      RAISE EXCEPTION 'Agency notice document link requires a fresh document_attached event after the latest unlink'
        USING ERRCODE = 'check_violation';
    END IF;

    IF doc_evidence_retained IS DISTINCT FROM true THEN
      UPDATE client_documents
      SET evidence_retained = true
      WHERE id = NEW.client_document_id
        AND company_id = NEW.company_id
        AND evidence_retained = false;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS agency_notice_documents_validate_active ON agency_notice_documents;
CREATE TRIGGER agency_notice_documents_validate_active
  BEFORE INSERT ON agency_notice_documents
  FOR EACH ROW EXECUTE FUNCTION validate_agency_notice_document_active();

CREATE OR REPLACE FUNCTION prevent_agency_notice_document_update() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'Agency notice document links are immutable'
    USING ERRCODE = 'check_violation';
END;
$$;

DROP TRIGGER IF EXISTS agency_notice_documents_immutable_update ON agency_notice_documents;
CREATE TRIGGER agency_notice_documents_immutable_update
  BEFORE UPDATE ON agency_notice_documents
  FOR EACH ROW EXECUTE FUNCTION prevent_agency_notice_document_update();

-- 20261206020000_create_form_941x_corrections.rb
CREATE OR REPLACE FUNCTION enforce_form_941x_quarter_hold() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.irs_disposition IS DISTINCT FROM 'pending' THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE'
    AND OLD.irs_disposition = 'pending'
    AND OLD.company_id = NEW.company_id
    AND OLD.tax_year = NEW.tax_year
    AND OLD.quarter = NEW.quarter
    AND OLD.amendment_track = NEW.amendment_track
    AND OLD.correction_group_id IS NOT DISTINCT FROM NEW.correction_group_id THEN
    RETURN NEW;
  END IF;

  -- Canonical lock order is Company -> quarter advisory lock: take the
  -- company row lock the foreign key check would take before the advisory
  -- lock, so a direct write cannot deadlock with a Company FOR UPDATE writer.
  PERFORM 1 FROM companies WHERE id = NEW.company_id FOR KEY SHARE;
  PERFORM pg_advisory_xact_lock(hashtext('form_941x_quarter:' || NEW.company_id::text || ':' || NEW.tax_year::text || ':' || NEW.quarter::text));

  IF EXISTS (
    SELECT 1
    FROM form_941x_corrections other
    WHERE other.company_id = NEW.company_id
      AND other.tax_year = NEW.tax_year
      AND other.quarter = NEW.quarter
      AND other.irs_disposition = 'pending'
      AND other.id IS DISTINCT FROM NEW.id
      AND (
        NEW.correction_group_id IS NULL
        OR other.correction_group_id IS DISTINCT FROM NEW.correction_group_id
        OR other.amendment_track = NEW.amendment_track
      )
  ) THEN
    RAISE EXCEPTION 'Another Form 941-X correction is already pending IRS disposition for this quarter'
      USING ERRCODE = 'check_violation';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS form_941x_corrections_quarter_hold ON form_941x_corrections;
CREATE TRIGGER form_941x_corrections_quarter_hold
  BEFORE INSERT OR UPDATE ON form_941x_corrections
  FOR EACH ROW EXECUTE FUNCTION enforce_form_941x_quarter_hold();

CREATE OR REPLACE FUNCTION validate_form_941x_evidence_documents() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  doc_id bigint;
  doc_archived_at timestamp without time zone;
  doc_scan_status varchar;
  doc_evidence_retained boolean;
BEGIN
  FOREACH doc_id IN ARRAY ARRAY[NEW.external_original_document_id, NEW.statute_extension_document_id] LOOP
    CONTINUE WHEN doc_id IS NULL;
    CONTINUE WHEN TG_OP = 'UPDATE'
      AND (doc_id = OLD.external_original_document_id OR doc_id = OLD.statute_extension_document_id);

    SELECT archived_at, scan_status, evidence_retained
    INTO doc_archived_at, doc_scan_status, doc_evidence_retained
    FROM client_documents
    WHERE id = doc_id
      AND company_id = NEW.company_id
    FOR UPDATE;

    IF FOUND THEN
      IF doc_archived_at IS NOT NULL THEN
        RAISE EXCEPTION 'Form 941-X evidence document must be active and unarchived'
          USING ERRCODE = 'check_violation';
      END IF;
      IF doc_scan_status IN ('infected', 'error', 'pending') THEN
        RAISE EXCEPTION 'Form 941-X evidence document cannot use a file with blocked scan status'
          USING ERRCODE = 'check_violation';
      END IF;
      IF doc_evidence_retained IS DISTINCT FROM true THEN
        UPDATE client_documents
        SET evidence_retained = true
        WHERE id = doc_id
          AND company_id = NEW.company_id
          AND evidence_retained = false;
      END IF;
    END IF;
  END LOOP;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS form_941x_corrections_validate_evidence ON form_941x_corrections;
CREATE TRIGGER form_941x_corrections_validate_evidence
  BEFORE INSERT OR UPDATE OF external_original_document_id, statute_extension_document_id ON form_941x_corrections
  FOR EACH ROW EXECUTE FUNCTION validate_form_941x_evidence_documents();

CREATE OR REPLACE FUNCTION guard_form_941x_filed_corrections() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status = 'filed' OR OLD.amendment_filing_record_id IS NOT NULL THEN
      RAISE EXCEPTION 'Filed Form 941-X corrections cannot be deleted'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN OLD;
  END IF;

  IF OLD.status = 'filed' OR OLD.amendment_filing_record_id IS NOT NULL THEN
    IF NEW.company_id IS DISTINCT FROM OLD.company_id
      OR NEW.tax_year IS DISTINCT FROM OLD.tax_year
      OR NEW.quarter IS DISTINCT FROM OLD.quarter
      OR NEW.amendment_track IS DISTINCT FROM OLD.amendment_track
      OR NEW.process_type IS DISTINCT FROM OLD.process_type THEN
      RAISE EXCEPTION 'Filed Form 941-X identity cannot be changed'
        USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.status = 'voided' THEN
      RAISE EXCEPTION 'Filed Form 941-X corrections cannot be voided locally'
        USING ERRCODE = 'check_violation';
    END IF;
    -- Release needs a nonblank string reference. abandoned_unfiled also
    -- needs the explicit unfiled confirmation and a nonblank string note;
    -- other outcomes need an ISO notice date or a nonblank string note.
    -- Unrelated metadata is not proof. Blank means only whitespace of any
    -- kind (tabs and newlines included).
    IF OLD.irs_disposition = 'pending'
      AND NEW.irs_disposition IS DISTINCT FROM 'pending'
      AND NOT COALESCE((
        NEW.irs_disposition_metadata IS NOT NULL
        AND jsonb_typeof(NEW.irs_disposition_metadata -> 'reference') = 'string'
        AND regexp_replace(NEW.irs_disposition_metadata ->> 'reference', '[[:space:]]', '', 'g') <> ''
        AND CASE WHEN NEW.irs_disposition = 'abandoned_unfiled' THEN
          (NEW.irs_disposition_metadata ->> 'unfiled_confirmation') = 'true'
          AND jsonb_typeof(NEW.irs_disposition_metadata -> 'note') = 'string'
          AND regexp_replace(NEW.irs_disposition_metadata ->> 'note', '[[:space:]]', '', 'g') <> ''
        ELSE
          (jsonb_typeof(NEW.irs_disposition_metadata -> 'notice_date') = 'string'
            AND (NEW.irs_disposition_metadata ->> 'notice_date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$')
          OR (jsonb_typeof(NEW.irs_disposition_metadata -> 'note') = 'string'
            AND regexp_replace(NEW.irs_disposition_metadata ->> 'note', '[[:space:]]', '', 'g') <> '')
        END
      ), false) THEN
      RAISE EXCEPTION 'Filed Form 941-X corrections need verified IRS disposition proof before release'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS form_941x_corrections_filed_guard ON form_941x_corrections;
CREATE TRIGGER form_941x_corrections_filed_guard
  BEFORE UPDATE OR DELETE ON form_941x_corrections
  FOR EACH ROW EXECUTE FUNCTION guard_form_941x_filed_corrections();

-- 20261206220000_create_employee_signed_form_upload_scans.rb
CREATE OR REPLACE FUNCTION guard_employee_signed_form_upload_scan_change() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP <> 'UPDATE' THEN
    RAISE EXCEPTION 'Signed form upload scan results must be retained' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id
    OR NEW.company_id IS DISTINCT FROM OLD.company_id
    OR NEW.employee_signed_form_upload_id IS DISTINCT FROM OLD.employee_signed_form_upload_id
    OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'Only the scan status of a signed form upload can change' USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.scan_status = 'infected' AND NEW.scan_status <> 'infected' THEN
    RAISE EXCEPTION 'An infected signed form upload stays infected' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.scan_status = 'not_scanned' AND OLD.scan_status <> 'not_scanned' THEN
    RAISE EXCEPTION 'A scanned signed form upload cannot return to not scanned' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS employee_signed_form_upload_scans_guard ON employee_signed_form_upload_scans;
CREATE TRIGGER employee_signed_form_upload_scans_guard BEFORE UPDATE OR DELETE ON employee_signed_form_upload_scans
  FOR EACH ROW EXECUTE FUNCTION guard_employee_signed_form_upload_scan_change();

DROP TRIGGER IF EXISTS employee_signed_form_upload_scans_no_truncate ON employee_signed_form_upload_scans;
CREATE TRIGGER employee_signed_form_upload_scans_no_truncate BEFORE TRUNCATE ON employee_signed_form_upload_scans
  FOR EACH STATEMENT EXECUTE FUNCTION guard_employee_signed_form_upload_scan_change();

-- 20261207060000_create_pay_period_fulfillment_steps.rb
CREATE OR REPLACE FUNCTION prevent_pay_period_fulfillment_step_event_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'pay_period_fulfillment_step_events are append-only'
    USING ERRCODE = 'check_violation';
END;
$$;

DROP TRIGGER IF EXISTS pay_period_fulfillment_step_events_append_only ON pay_period_fulfillment_step_events;
CREATE TRIGGER pay_period_fulfillment_step_events_append_only
  BEFORE UPDATE OR DELETE ON pay_period_fulfillment_step_events
  FOR EACH ROW EXECUTE FUNCTION prevent_pay_period_fulfillment_step_event_mutation();

DROP TRIGGER IF EXISTS pay_period_fulfillment_step_events_no_truncate ON pay_period_fulfillment_step_events;
CREATE TRIGGER pay_period_fulfillment_step_events_no_truncate
  BEFORE TRUNCATE ON pay_period_fulfillment_step_events
  FOR EACH STATEMENT EXECUTE FUNCTION prevent_pay_period_fulfillment_step_event_mutation();

-- 20261211235500_create_employee_legal_texts.rb
CREATE OR REPLACE FUNCTION prevent_published_employee_legal_text_mutation() RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    IF EXISTS (SELECT 1 FROM employee_legal_texts WHERE status = 'published') THEN
      RAISE EXCEPTION 'published employee_legal_texts rows are immutable; they cannot be truncated'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN NULL;
  END IF;
  IF OLD.status = 'published' THEN
    RAISE EXCEPTION 'published employee_legal_texts rows are immutable; create a new version instead'
      USING ERRCODE = 'check_violation';
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_legal_texts_immutable ON employee_legal_texts;
CREATE TRIGGER employee_legal_texts_immutable
BEFORE UPDATE OR DELETE ON employee_legal_texts
FOR EACH ROW
EXECUTE FUNCTION prevent_published_employee_legal_text_mutation();

DROP TRIGGER IF EXISTS employee_legal_texts_no_truncate ON employee_legal_texts;
CREATE TRIGGER employee_legal_texts_no_truncate
BEFORE TRUNCATE ON employee_legal_texts
FOR EACH STATEMENT
EXECUTE FUNCTION prevent_published_employee_legal_text_mutation();

-- 20261220140000_create_onboarding_form_tracker.rb
CREATE OR REPLACE FUNCTION prevent_employee_form_search_mutation()
RETURNS trigger AS $$
BEGIN
  RAISE EXCEPTION 'employee_form_searches are append-only';
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS employee_form_searches_append_only ON employee_form_searches;
CREATE TRIGGER employee_form_searches_append_only
BEFORE UPDATE OR DELETE ON employee_form_searches
FOR EACH ROW EXECUTE FUNCTION prevent_employee_form_search_mutation();
DROP TRIGGER IF EXISTS employee_form_searches_no_truncate ON employee_form_searches;
CREATE TRIGGER employee_form_searches_no_truncate BEFORE TRUNCATE ON employee_form_searches
FOR EACH STATEMENT EXECUTE FUNCTION prevent_employee_form_search_mutation();
