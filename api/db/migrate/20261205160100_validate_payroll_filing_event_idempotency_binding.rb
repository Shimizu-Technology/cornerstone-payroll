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
            OR NEW.amendment_track IS DISTINCT FROM OLD.amendment_track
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
                OR (parent_row.agency <> NEW.agency AND NOT (NEW.filing_type = 'w2_gu_w3_ss' AND parent_row.agency = 'legacy'))
                OR (parent_row.filing_kind = 'amendment' AND (parent_row.amendment_track <> NEW.amendment_track OR parent_row.sequence_number >= NEW.sequence_number)) THEN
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
end
