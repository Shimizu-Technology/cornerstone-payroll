# frozen_string_literal: true

# M4.5 p1.02 finalizer migration: adds NOT VALID composite tenant foreign keys
# backed by the concurrent tenant-key indexes, validates all lineage check
# constraints and FKs, drops the two legacy unconditional identity indexes,
# installs the lineage immutability/validation triggers (BEFORE INSERT OR UPDATE
# and DEFERRABLE INITIALLY DEFERRED supersession-replacement constraint trigger)
# on payroll_filing_records, and updates client_documents retention triggers.
#
# Deployment prerequisite: run this final trigger & legacy-index swap during
# WRITE_MAINTENANCE with background workers drained.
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
        "Lineage-preserved or multi-attempt payroll filing records exist and must be retained. Roll back only to a lineage-aware build, or fix forward."
    end

    execute <<~SQL
      DROP TRIGGER IF EXISTS payroll_filing_records_supersession_replacement_delete ON payroll_filing_records;
      DROP FUNCTION IF EXISTS enforce_payroll_filing_record_supersession_replacement_delete();
      DROP TRIGGER IF EXISTS payroll_filing_records_supersession_replacement ON payroll_filing_records;
      DROP FUNCTION IF EXISTS enforce_payroll_filing_record_supersession_replacement();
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

    remove_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_external_original_doc_tenant"
    remove_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_effective_baseline_tenant"
    remove_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_supersedes_tenant"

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
    execute "SET LOCAL lock_timeout = '5s'"

    add_foreign_key :payroll_filing_records, :payroll_filing_records,
      column: %i[supersedes_filing_record_id company_id],
      primary_key: %i[id company_id],
      name: "fk_payroll_filing_records_supersedes_tenant",
      on_delete: :restrict,
      validate: false
    add_foreign_key :payroll_filing_records, :payroll_filing_records,
      column: %i[effective_baseline_filing_record_id company_id],
      primary_key: %i[id company_id],
      name: "fk_payroll_filing_records_effective_baseline_tenant",
      on_delete: :restrict,
      validate: false
    add_foreign_key :payroll_filing_records, :client_documents,
      column: %i[external_original_document_id company_id],
      primary_key: %i[id company_id],
      name: "fk_payroll_filing_records_external_original_doc_tenant",
      on_delete: :restrict,
      validate: false

    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_filing_kind"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_sequence_number"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_amendment_track"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_no_self_supersede"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_amendment_origin"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_replacement_original_parent"
    validate_check_constraint :payroll_filing_records, name: "payroll_filing_records_lineage_preserved_required"
    validate_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_target_consistency"

    validate_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_supersedes_tenant"
    validate_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_effective_baseline_tenant"
    validate_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_external_original_doc_tenant"

    remove_index :payroll_filing_records, name: "idx_payroll_filings_annual_identity"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_quarterly_identity"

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
        IF OLD.archived_at IS NULL AND NEW.archived_at IS NOT NULL THEN
          PERFORM 1 FROM client_documents WHERE id = OLD.id FOR UPDATE;
          IF OLD.evidence_retained = true OR NEW.evidence_retained = true OR
            EXISTS (SELECT 1 FROM payroll_filing_events WHERE company_id = OLD.company_id AND evidence_document_id = OLD.id) OR
            EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id) THEN
            RAISE EXCEPTION 'Retained compliance evidence cannot be archived';
          END IF;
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
