# frozen_string_literal: true

require_relative "support/demo_shape_migration_functions"

# M4.5 p1.06: protects client_documents referenced as Form 941-X
# external-original or statute-extension proof from deletion or archival, and
# blocks demo legacy-shape revert once a company records Form 941-X rows.
class ProtectForm941xRetainedDocuments < ActiveRecord::Migration[8.1]
  # Keep #down above #up so DatabaseIntegrity's migration function scanner
  # records the current (#up) versions of updated functions last.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE form_941x_corrections IN ACCESS EXCLUSIVE MODE"
    # Restoring the pre-941-X guards would let proof and demo companies that
    # Form 941-X rows depend on be deleted or reverted.
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM form_941x_corrections)")
      raise ActiveRecord::IrreversibleMigration,
        "Form 941-X corrections exist, so their retained-proof guards must stay. Turn off the module switch and roll back application code instead."
    end

    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_retained_client_documents() RETURNS trigger AS $$
      BEGIN
        IF OLD.evidence_retained = true OR
          EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id) OR
          EXISTS (SELECT 1 FROM agency_notice_documents WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
          EXISTS (SELECT 1 FROM agency_notice_events WHERE company_id = OLD.company_id AND client_document_id = OLD.id) THEN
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
            EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id) OR
            EXISTS (SELECT 1 FROM agency_notice_documents WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
            EXISTS (SELECT 1 FROM agency_notice_events WHERE company_id = OLD.company_id AND client_document_id = OLD.id) THEN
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

    execute DemoShapeMigrationFunctions.schema_sql(current_schema, include_agency_notices: true, include_form_941x: false)
  end

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_retained_client_documents() RETURNS trigger AS $$
      BEGIN
        IF OLD.evidence_retained = true OR
          EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id) OR
          EXISTS (SELECT 1 FROM agency_notice_documents WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
          EXISTS (SELECT 1 FROM agency_notice_events WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
          EXISTS (SELECT 1 FROM form_941x_corrections WHERE company_id = OLD.company_id AND (external_original_document_id = OLD.id OR statute_extension_document_id = OLD.id)) THEN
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
            EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id) OR
            EXISTS (SELECT 1 FROM agency_notice_documents WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
            EXISTS (SELECT 1 FROM agency_notice_events WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
            EXISTS (SELECT 1 FROM form_941x_corrections WHERE company_id = OLD.company_id AND (external_original_document_id = OLD.id OR statute_extension_document_id = OLD.id)) THEN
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

    execute DemoShapeMigrationFunctions.schema_sql(current_schema, include_agency_notices: true, include_form_941x: true)
  end
end
