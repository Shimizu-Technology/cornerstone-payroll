# frozen_string_literal: true

# M4.5 p2.04: protects client_documents linked as fulfillment step proof
# (the current pay_period_fulfillment_steps.proof_document_id, and every
# document ever recorded in pay_period_fulfillment_step_events) from deletion
# or archival, alongside the other retained compliance evidence.
class ProtectFulfillmentStepProofDocuments < ActiveRecord::Migration[8.1]
  # Keep #down above #up so DatabaseIntegrity's migration function scanner
  # records the current (#up) versions of updated functions last.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # Restoring the previous functions would leave recorded step proof
    # unprotected, so refuse while any proof link exists.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE pay_period_fulfillment_steps, pay_period_fulfillment_step_events IN ACCESS EXCLUSIVE MODE"
    if connection.select_value(<<~SQL)
      SELECT EXISTS (SELECT 1 FROM pay_period_fulfillment_steps WHERE proof_document_id IS NOT NULL) OR
        EXISTS (SELECT 1 FROM pay_period_fulfillment_step_events WHERE client_document_id IS NOT NULL)
    SQL
      raise ActiveRecord::IrreversibleMigration,
        "Fulfillment step proof must be kept. Turn off payroll.firm_ops and roll back application code instead."
    end

    execute <<~SQL
      CREATE OR REPLACE FUNCTION protect_retained_client_documents() RETURNS trigger AS $$
      BEGIN
        IF OLD.evidence_retained = true OR
          EXISTS (SELECT 1 FROM payroll_filing_records WHERE company_id = OLD.company_id AND external_original_document_id = OLD.id) OR
          EXISTS (SELECT 1 FROM agency_notice_documents WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
          EXISTS (SELECT 1 FROM agency_notice_events WHERE company_id = OLD.company_id AND client_document_id = OLD.id) OR
          EXISTS (SELECT 1 FROM form_941x_corrections WHERE company_id = OLD.company_id AND (external_original_document_id = OLD.id OR statute_extension_document_id = OLD.id)) OR
          EXISTS (SELECT 1 FROM w2c_correction_batches WHERE company_id = OLD.company_id AND (ssa_external_original_document_id = OLD.id OR drt_external_original_document_id = OLD.id)) THEN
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
            EXISTS (SELECT 1 FROM form_941x_corrections WHERE company_id = OLD.company_id AND (external_original_document_id = OLD.id OR statute_extension_document_id = OLD.id)) OR
            EXISTS (SELECT 1 FROM w2c_correction_batches WHERE company_id = OLD.company_id AND (ssa_external_original_document_id = OLD.id OR drt_external_original_document_id = OLD.id)) THEN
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

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    execute <<~SQL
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
    SQL
  end
end
