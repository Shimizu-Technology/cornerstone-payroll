# frozen_string_literal: true

# M4.5 p1.02 companion migration: validates the staged lineage check constraints
# and composite tenant foreign keys, drops the two legacy unconditional identity
# indexes, installs the preserved-lineage immutability BEFORE UPDATE trigger on
# payroll_filing_records, and extends client_documents retention triggers to
# protect external_original_document_id references.
class ValidateAndSwapPayrollFilingRecordLineage < ActiveRecord::Migration[8.1]
  # Keep #down above #up so DatabaseIntegrity's migration function scanner
  # records the current (#up) versions of updated functions last.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE payroll_filing_records IN ACCESS EXCLUSIVE MODE"

    has_lineage = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM payroll_filing_records
        WHERE filing_kind <> 'original'
          OR sequence_number <> 1
          OR amendment_track <> ''
          OR lineage_preserved = true
          OR superseded_at IS NOT NULL
          OR correction_group_id IS NOT NULL
          OR supersedes_filing_record_id IS NOT NULL
          OR effective_baseline_filing_record_id IS NOT NULL
          OR external_original_reference IS NOT NULL
          OR external_original_document_id IS NOT NULL
      )
    SQL
    if has_lineage
      raise ActiveRecord::IrreversibleMigration,
        "Lineage-preserved or multi-attempt payroll filing records exist and must be retained. Roll back at the application layer."
    end

    execute <<~SQL
      DROP TRIGGER IF EXISTS payroll_filing_records_lineage_immutability ON payroll_filing_records;
      DROP FUNCTION IF EXISTS protect_payroll_filing_records_lineage();

      CREATE OR REPLACE FUNCTION protect_retained_client_documents() RETURNS trigger AS $$
      BEGIN
        IF OLD.evidence_retained = true THEN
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

      CREATE OR REPLACE FUNCTION protect_hard_retained_client_documents_update() RETURNS trigger AS $$
      BEGIN
        IF OLD.evidence_retained = true AND NEW.evidence_retained = false THEN
          RAISE EXCEPTION 'Retained compliance evidence flag cannot be cleared';
        END IF;
        IF (OLD.evidence_retained = true OR NEW.evidence_retained = true OR
            EXISTS (SELECT 1 FROM payroll_filing_events WHERE company_id = OLD.company_id AND evidence_document_id = OLD.id)) AND
          OLD.archived_at IS NULL AND NEW.archived_at IS NOT NULL THEN
          RAISE EXCEPTION 'Retained compliance evidence cannot be archived';
        END IF;
        IF OLD.evidence_retained = false AND NEW.evidence_retained = true AND NEW.archived_at IS NOT NULL THEN
          RAISE EXCEPTION 'Archived files cannot be marked as retained compliance evidence';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;
    SQL

    add_index :payroll_filing_records,
      %i[company_id filing_type tax_year agency],
      unique: true,
      where: "quarter IS NULL",
      name: "idx_payroll_filings_annual_identity"
    add_index :payroll_filing_records,
      %i[company_id filing_type tax_year quarter],
      unique: true,
      where: "quarter IS NOT NULL",
      name: "idx_payroll_filings_quarterly_identity"
  end

  def up
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_filing_kind"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_sequence_number"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_amendment_track"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_no_self_supersede"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_amendment_origin"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_replacement_original_parent"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_lineage_preserved_required"

    validate_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_supersedes_tenant"
    validate_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_effective_baseline_tenant"
    validate_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_external_original_doc_tenant"

    execute "SET LOCAL lock_timeout = '5s'"

    remove_index :payroll_filing_records, name: "idx_payroll_filings_annual_identity"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_quarterly_identity"

    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_payroll_filing_records_lineage() RETURNS trigger AS $$
      BEGIN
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
            OR NEW.lineage_preserved <> true
            OR EXISTS (
              SELECT 1 FROM payroll_filing_records child
              WHERE child.company_id = OLD.company_id
                AND child.filing_kind = 'amendment'
                AND child.supersedes_filing_record_id = OLD.id
            ) THEN
            RAISE EXCEPTION 'Filing record cannot be superseded in its current state';
          END IF;
          RETURN NEW;
        END IF;

        IF NEW.status IS DISTINCT FROM OLD.status THEN
          IF OLD.status = 'submitted' AND NEW.status IN ('accepted', 'accepted_with_errors', 'rejected') THEN
            RETURN NEW;
          ELSIF OLD.status IN ('accepted', 'accepted_with_errors')
            AND NEW.status = 'needs_correction'
            AND NEW.resolved_at IS NOT DISTINCT FROM OLD.resolved_at
            AND NOT EXISTS (
              SELECT 1 FROM payroll_filing_records child
              WHERE child.company_id = OLD.company_id
                AND child.filing_kind = 'amendment'
                AND child.supersedes_filing_record_id = OLD.id
            ) THEN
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
      CREATE TRIGGER payroll_filing_records_lineage_immutability BEFORE UPDATE ON payroll_filing_records
        FOR EACH ROW EXECUTE FUNCTION protect_payroll_filing_records_lineage();

      CREATE OR REPLACE FUNCTION protect_retained_client_documents() RETURNS trigger AS $$
      BEGIN
        IF OLD.evidence_retained = true OR
          EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id) THEN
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

      CREATE OR REPLACE FUNCTION protect_hard_retained_client_documents_update() RETURNS trigger AS $$
      BEGIN
        IF OLD.evidence_retained = true AND NEW.evidence_retained = false THEN
          RAISE EXCEPTION 'Retained compliance evidence flag cannot be cleared';
        END IF;
        IF (OLD.evidence_retained = true OR NEW.evidence_retained = true OR
            EXISTS (SELECT 1 FROM payroll_filing_events WHERE company_id = OLD.company_id AND evidence_document_id = OLD.id) OR
            EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id)) AND
          OLD.archived_at IS NULL AND NEW.archived_at IS NOT NULL THEN
          RAISE EXCEPTION 'Retained compliance evidence cannot be archived';
        END IF;
        IF OLD.evidence_retained = false AND NEW.evidence_retained = true AND NEW.archived_at IS NOT NULL THEN
          RAISE EXCEPTION 'Archived files cannot be marked as retained compliance evidence';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;
    SQL
  end
end
