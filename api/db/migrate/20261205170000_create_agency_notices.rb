# frozen_string_literal: true

# M4.5 p1.10: staff-only Employer Payroll Agency Notice queue, append-only
# event timeline, and active notice-document links with RLS isolation.
class CreateAgencyNotices < ActiveRecord::Migration[8.1]
  TABLES = %w[
    agency_notices
    agency_notice_events
    agency_notice_documents
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_agency_notices_table
    create_agency_notice_events_table
    create_agency_notice_documents_table
    install_triggers
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Agency notice records and proof history must be retained. Turn off the module switch and roll back application code instead."
    end

    execute <<~SQL
      DROP TRIGGER IF EXISTS agency_notice_documents_require_history_event ON agency_notice_documents;
      DROP FUNCTION IF EXISTS enforce_agency_notice_document_history();
      DROP TRIGGER IF EXISTS agency_notice_documents_validate_active ON agency_notice_documents;
      DROP FUNCTION IF EXISTS validate_agency_notice_document_active();
      DROP TRIGGER IF EXISTS agency_notice_events_validate_document ON agency_notice_events;
      DROP FUNCTION IF EXISTS validate_agency_notice_event_document();
      DROP TRIGGER IF EXISTS agency_notice_events_no_truncate ON agency_notice_events;
      DROP TRIGGER IF EXISTS agency_notice_events_append_only ON agency_notice_events;
      DROP FUNCTION IF EXISTS prevent_agency_notice_event_mutation();
    SQL

    drop_table :agency_notice_documents
    drop_table :agency_notice_events
    drop_table :agency_notices
  end

  private

  def create_agency_notices_table
    create_table :agency_notices do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :agency, null: false
      t.string :notice_code, null: false
      t.string :title, null: false
      t.integer :tax_year
      t.integer :quarter
      t.date :notice_date, null: false
      t.date :received_on, null: false
      t.date :response_due_on
      t.references :assigned_to, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :status, null: false, default: "open"
      t.string :disposition
      t.text :resolution_summary
      t.string :receipt_reference
      t.bigint :linked_filing_record_id
      t.references :created_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :resolved_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :resolved_at
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_agency_notices_tenant_key
      t.index %i[company_id status response_due_on], name: :idx_agency_notices_company_status_due
      t.index %i[assigned_to_id status], name: :idx_agency_notices_assignee_status
      t.index %i[company_id linked_filing_record_id],
        where: "linked_filing_record_id IS NOT NULL",
        name: :idx_agency_notices_company_filing

      t.check_constraint "agency IN ('irs', 'ssa', 'guam_drt', 'guam_dol', 'other')",
        name: :agency_notices_agency_check
      t.check_constraint "char_length(btrim(notice_code)) BETWEEN 1 AND 100",
        name: :agency_notices_notice_code_check
      t.check_constraint "char_length(btrim(title)) BETWEEN 1 AND 255",
        name: :agency_notices_title_check
      t.check_constraint "tax_year IS NULL OR (tax_year >= 2000 AND tax_year <= 2100)",
        name: :agency_notices_tax_year_check
      t.check_constraint "quarter IS NULL OR (quarter >= 1 AND quarter <= 4)",
        name: :agency_notices_quarter_check
      t.check_constraint "quarter IS NULL OR tax_year IS NOT NULL",
        name: :agency_notices_quarter_requires_tax_year_check
      t.check_constraint "received_on >= notice_date",
        name: :agency_notices_received_on_check
      t.check_constraint "status IN ('open', 'in_progress', 'response_sent', 'resolved', 'closed_no_action')",
        name: :agency_notices_status_check
      t.check_constraint <<~SQL.squish, name: :agency_notices_disposition_values_check
        disposition IS NULL OR disposition IN (
          'resolved_no_balance',
          'amended_filing_submitted',
          'payment_submitted',
          'penalty_abated',
          'routed_to_tax',
          'duplicate_or_no_action',
          'other'
        )
      SQL
      t.check_constraint "status NOT IN ('resolved', 'closed_no_action') OR (disposition IS NOT NULL AND btrim(disposition) <> '')",
        name: :agency_notices_closed_requires_disposition_check
      t.check_constraint "status NOT IN ('resolved', 'closed_no_action') OR (resolved_at IS NOT NULL AND resolved_by_id IS NOT NULL)",
        name: :agency_notices_closed_requires_resolution_actor_check
    end

    add_foreign_key :agency_notices, :payroll_filing_records,
      column: %i[linked_filing_record_id company_id],
      primary_key: %i[id company_id],
      name: :fk_agency_notices_linked_filing_record_tenant,
      on_delete: :restrict
  end

  def create_agency_notice_events_table
    create_table :agency_notice_events do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :agency_notice_id, null: false
      t.references :actor, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :event_type, null: false
      t.bigint :client_document_id
      t.string :from_status
      t.string :to_status
      t.text :note
      t.jsonb :metadata, null: false, default: {}
      t.datetime :occurred_at, null: false
      t.timestamps

      t.index %i[agency_notice_id occurred_at id], name: :idx_agency_notice_events_timeline
      t.index %i[company_id client_document_id],
        where: "client_document_id IS NOT NULL",
        name: :idx_agency_notice_events_company_document

      t.check_constraint <<~SQL.squish, name: :agency_notice_events_event_type_check
        event_type IN (
          'created',
          'assigned',
          'note_added',
          'document_attached',
          'document_unlinked',
          'status_changed',
          'response_recorded',
          'resolved',
          'reopened'
        )
      SQL
      t.check_constraint "jsonb_typeof(metadata) = 'object'",
        name: :agency_notice_events_metadata_check
      t.check_constraint <<~SQL.squish, name: :agency_notice_events_document_event_type_check
        (event_type IN ('document_attached', 'document_unlinked') AND client_document_id IS NOT NULL)
        OR (event_type NOT IN ('document_attached', 'document_unlinked') AND client_document_id IS NULL)
      SQL
    end

    add_foreign_key :agency_notice_events, :agency_notices,
      column: %i[agency_notice_id company_id],
      primary_key: %i[id company_id],
      name: :fk_agency_notice_events_notice_tenant,
      on_delete: :restrict
    add_foreign_key :agency_notice_events, :client_documents,
      column: %i[client_document_id company_id],
      primary_key: %i[id company_id],
      name: :fk_agency_notice_events_document_tenant,
      on_delete: :restrict
  end

  def create_agency_notice_documents_table
    create_table :agency_notice_documents do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :agency_notice_id, null: false
      t.bigint :client_document_id, null: false
      t.references :attached_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :role, null: false, default: "notice_copy"
      t.timestamps

      t.index %i[company_id agency_notice_id client_document_id],
        unique: true,
        name: :idx_agency_notice_documents_unique_link
      t.index %i[company_id client_document_id],
        name: :idx_agency_notice_documents_company_document

      t.check_constraint "role IN ('notice_copy', 'response_packet', 'agency_receipt', 'supporting_evidence')",
        name: :agency_notice_documents_role_check
    end

    add_foreign_key :agency_notice_documents, :agency_notices,
      column: %i[agency_notice_id company_id],
      primary_key: %i[id company_id],
      name: :fk_agency_notice_documents_notice_tenant,
      on_delete: :restrict
    add_foreign_key :agency_notice_documents, :client_documents,
      column: %i[client_document_id company_id],
      primary_key: %i[id company_id],
      name: :fk_agency_notice_documents_document_tenant,
      on_delete: :restrict
  end

  def install_triggers
    execute <<~SQL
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
        IF TG_OP = 'UPDATE' THEN
          IF NEW.company_id IS DISTINCT FROM OLD.company_id
            OR NEW.agency_notice_id IS DISTINCT FROM OLD.agency_notice_id
            OR NEW.client_document_id IS DISTINCT FROM OLD.client_document_id THEN
            RAISE EXCEPTION 'Agency notice document links cannot be retargeted'
              USING ERRCODE = 'check_violation';
          END IF;

          PERFORM 1 FROM companies WHERE id = NEW.company_id FOR KEY SHARE;
          SELECT archived_at, scan_status
          INTO doc_archived_at, doc_scan_status
          FROM client_documents
          WHERE id = NEW.client_document_id
            AND company_id = NEW.company_id
          FOR SHARE;

          IF FOUND THEN
            IF doc_archived_at IS NOT NULL THEN
              RAISE EXCEPTION 'Agency notice document must be active and unarchived'
                USING ERRCODE = 'check_violation';
            END IF;
            IF doc_scan_status IN ('infected', 'error', 'pending') THEN
              RAISE EXCEPTION 'Agency notice document cannot use a file with blocked scan status'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;
          RETURN NEW;
        END IF;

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
        BEFORE INSERT OR UPDATE ON agency_notice_documents
        FOR EACH ROW EXECUTE FUNCTION validate_agency_notice_document_active();

      CREATE OR REPLACE FUNCTION enforce_agency_notice_document_history() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        attached_count bigint;
        unlinked_count bigint;
      BEGIN
        IF NOT EXISTS (
          SELECT 1
          FROM agency_notice_documents d
          WHERE d.id = NEW.id
        ) THEN
          RETURN NULL;
        END IF;

        SELECT
          COUNT(*) FILTER (WHERE e.event_type = 'document_attached'),
          COUNT(*) FILTER (WHERE e.event_type = 'document_unlinked')
        INTO attached_count, unlinked_count
        FROM agency_notice_events e
        WHERE e.company_id = NEW.company_id
          AND e.agency_notice_id = NEW.agency_notice_id
          AND e.client_document_id = NEW.client_document_id
          AND e.event_type IN ('document_attached', 'document_unlinked');

        IF attached_count <= unlinked_count THEN
          RAISE EXCEPTION 'Agency notice document link requires a durable document_attached event in the same transaction'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NULL;
      END;
      $$;

      DROP TRIGGER IF EXISTS agency_notice_documents_require_history_event ON agency_notice_documents;
      CREATE CONSTRAINT TRIGGER agency_notice_documents_require_history_event
        AFTER INSERT ON agency_notice_documents
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW EXECUTE FUNCTION enforce_agency_notice_document_history();
    SQL
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
