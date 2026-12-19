# frozen_string_literal: true

# M4.5 p1.03 finalizer migration: validates the payroll_filing_events
# idempotency-binding check constraints and refines
# protect_payroll_filing_records_lineage() to enforce amendment-chain track
# and sequence ordering when an amendment supersedes an earlier amendment.
class ValidatePayrollFilingEventIdempotencyBinding < ActiveRecord::Migration[8.1]
  # Keep #down above #up so DatabaseIntegrity's migration function scanner
  # records the current (#up) version of protect_payroll_filing_records_lineage last.
  def down
    execute "SET LOCAL lock_timeout = '5s'"

    execute <<~SQL
      DROP TRIGGER IF EXISTS payroll_filing_events_document_guard ON payroll_filing_events;
      DROP FUNCTION IF EXISTS protect_payroll_filing_events_document();
    SQL

    execute <<~SQL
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
    SQL
  end

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    validate_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_filing_kind"
    validate_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_amendment_track"
    validate_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_sequence_number"
    validate_check_constraint :payroll_filing_events, name: "payroll_filing_events_correction_record_pair"
    validate_check_constraint :payroll_filing_events, name: "payroll_filing_events_correction_record_type"
    validate_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_evidence_digest"

    execute <<~'SQL'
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
    SQL
  end
end
