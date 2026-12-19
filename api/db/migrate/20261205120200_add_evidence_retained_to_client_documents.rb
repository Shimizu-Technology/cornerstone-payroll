# frozen_string_literal: true

# M4.5 p1.01: marks client_documents attached as immutable compliance evidence
# so neither direct SQL nor application archival/deletion can remove, archive,
# or clear retention once stamped.
class AddEvidenceRetainedToClientDocuments < ActiveRecord::Migration[8.1]
  # Keep #down above #up so DatabaseIntegrity's migration function scanner
  # records the current (#up) version of protect_retained_client_documents last.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE client_documents IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM client_documents WHERE evidence_retained = true)")
      raise ActiveRecord::IrreversibleMigration,
        "Retained compliance evidence flags exist on client_documents and must be preserved."
    end

    execute <<~SQL
      DROP TRIGGER IF EXISTS hard_retained_client_documents_update ON client_documents;
      DROP FUNCTION IF EXISTS protect_hard_retained_client_documents_update();

      CREATE OR REPLACE FUNCTION protect_retained_client_documents() RETURNS trigger AS $$
      BEGIN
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
    SQL

    remove_column :client_documents, :evidence_retained
  end

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :client_documents, :evidence_retained, :boolean, default: false, null: false

    execute <<~SQL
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
      DROP TRIGGER IF EXISTS hard_retained_client_documents_update ON client_documents;
      CREATE TRIGGER hard_retained_client_documents_update BEFORE UPDATE ON client_documents
        FOR EACH ROW EXECUTE FUNCTION protect_hard_retained_client_documents_update();
    SQL
  end
end
