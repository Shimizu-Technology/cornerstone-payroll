# frozen_string_literal: true

# M4.5 p1.06: Guam-adjusted IRS Form 941-X correction intake with RLS
# isolation, composite tenant foreign keys, a concurrency-safe quarter
# overlap hold that releases only on a verified terminal IRS disposition, and a
# guard that keeps filed corrections from being voided or released without
# recorded IRS proof.
#
# Later slices (p1.07 statutory clocks, p1.08 Schedule B / Part 2 / W-2c
# linkage, p1.09 paired correction groups) layer onto the nullable columns
# created here without changing the base table.
class CreateForm941xCorrections < ActiveRecord::Migration[8.1]
  TABLE = "form_941x_corrections"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_corrections_table
    add_tenant_foreign_keys
    install_triggers
    install_rls_policy
  end

  def down
    if connection.select_value("SELECT 1 FROM schema_migrations WHERE version = '20261206020100'")
      raise ActiveRecord::IrreversibleMigration,
        "Roll back 20261206020100_protect_form_941x_retained_documents before rolling back 20261206020000_create_form_941x_corrections"
    end

    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")
      raise ActiveRecord::IrreversibleMigration,
        "Form 941-X correction records must be retained. Turn off the module switch and roll back application code instead."
    end

    execute <<~SQL
      DROP TRIGGER IF EXISTS form_941x_corrections_filed_guard ON form_941x_corrections;
      DROP FUNCTION IF EXISTS guard_form_941x_filed_corrections();
      DROP TRIGGER IF EXISTS form_941x_corrections_validate_evidence ON form_941x_corrections;
      DROP FUNCTION IF EXISTS validate_form_941x_evidence_documents();
      DROP TRIGGER IF EXISTS form_941x_corrections_quarter_hold ON form_941x_corrections;
      DROP FUNCTION IF EXISTS enforce_form_941x_quarter_hold();
    SQL

    drop_table :form_941x_corrections
  end

  private

  def create_corrections_table
    create_table :form_941x_corrections do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.integer :tax_year, null: false
      t.integer :quarter, null: false
      t.integer :sequence_number, null: false
      t.string :process_type, null: false
      t.string :amendment_track, null: false
      t.string :status, null: false, default: "draft"
      t.string :irs_disposition, null: false, default: "pending"
      t.jsonb :verified_applied_deltas
      t.jsonb :irs_disposition_metadata, null: false, default: {}
      t.datetime :irs_disposition_recorded_at
      t.references :irs_disposition_recorded_by, foreign_key: { to_table: :users, on_delete: :restrict }

      t.bigint :original_filing_record_id
      t.jsonb :external_original_reference
      t.bigint :external_original_document_id
      t.bigint :amendment_filing_record_id
      # FK to w2c_correction_batches arrives with the CAWR linkage slice.
      t.bigint :linked_w2c_batch_id
      t.bigint :paired_941x_correction_id
      t.string :correction_group_id, limit: 36

      t.date :discovery_date
      t.date :expected_filing_date
      t.jsonb :qualifying_postmark_proof

      t.string :overreporting_recovery_kind
      t.text :unpaid_assessment_reference
      t.boolean :prior_claim_for_same_overpayment, null: false, default: false
      t.text :prior_claim_reference
      t.string :overpayment_category_key
      t.text :distinct_overpayment_note
      t.boolean :irs_adjustment_impermissible_notice, null: false, default: false
      t.text :irs_impermissible_notice_reference

      t.date :overpayment_paid_on
      t.decimal :lookback_eligible_payment_total, precision: 14, scale: 2
      t.date :underpayment_paid_on
      t.text :underpayment_payment_reference
      t.string :interest_free_exclusion_reason

      t.date :three_year_expires_on
      t.date :two_year_payment_expires_on
      t.date :refund_statute_expires_on
      t.date :assessment_statute_expires_on

      t.boolean :has_statute_consent_agreement, null: false, default: false
      t.date :consent_executed_on
      t.date :consent_assessment_expires_on
      t.date :consent_refund_expires_on
      t.text :statute_extension_authority
      t.bigint :statute_extension_document_id
      t.decimal :statute_extension_recoverable_cap, precision: 14, scale: 2

      t.boolean :includes_us_fit_withholding, null: false, default: false
      t.boolean :irc_3509_applicable, null: false, default: false
      t.boolean :manual_cpa_review_required, null: false, default: false
      t.jsonb :manual_cpa_review_reasons, null: false, default: []

      t.jsonb :line_values, null: false, default: {}
      t.decimal :total_tax_correction, precision: 14, scale: 2, null: false, default: 0
      t.datetime :baseline_verified_at
      t.references :baseline_verified_by, foreign_key: { to_table: :users, on_delete: :restrict }

      t.string :schedule_b_mode
      t.jsonb :amended_schedule_b
      t.text :part4_explanation
      t.jsonb :part2_certifications, null: false, default: {}
      t.jsonb :cawr_w2_certification, null: false, default: {}

      t.string :inputs_fingerprint
      t.references :prepared_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :reviewed_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :reviewed_at
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_form_941x_corrections_tenant_key
      t.index %i[company_id tax_year quarter sequence_number],
        unique: true,
        name: :idx_form_941x_corrections_quarter_sequence
      t.index %i[company_id tax_year quarter amendment_track],
        unique: true,
        where: "irs_disposition = 'pending'",
        name: :idx_form_941x_corrections_pending_quarter_track
      t.index %i[company_id external_original_document_id],
        where: "external_original_document_id IS NOT NULL",
        name: :idx_form_941x_corrections_external_original_document
      t.index %i[company_id statute_extension_document_id],
        where: "statute_extension_document_id IS NOT NULL",
        name: :idx_form_941x_corrections_statute_extension_document
      t.index %i[company_id original_filing_record_id],
        where: "original_filing_record_id IS NOT NULL",
        name: :idx_form_941x_corrections_original_filing
      t.index %i[company_id amendment_filing_record_id],
        unique: true,
        where: "amendment_filing_record_id IS NOT NULL",
        name: :idx_form_941x_corrections_amendment_filing
      t.index %i[company_id paired_941x_correction_id],
        where: "paired_941x_correction_id IS NOT NULL",
        name: :idx_form_941x_corrections_paired
      t.index %i[company_id correction_group_id],
        where: "correction_group_id IS NOT NULL",
        name: :idx_form_941x_corrections_group

      t.check_constraint "tax_year BETWEEN 2000 AND 2100", name: :form_941x_corrections_tax_year_check
      t.check_constraint "quarter BETWEEN 1 AND 4", name: :form_941x_corrections_quarter_check
      t.check_constraint "sequence_number >= 1", name: :form_941x_corrections_sequence_check
      t.check_constraint "process_type IN ('underreported', 'overreported_adjustment', 'overreported_claim')",
        name: :form_941x_corrections_process_type_check
      t.check_constraint "amendment_track IN ('adjustment', 'claim')",
        name: :form_941x_corrections_amendment_track_check
      t.check_constraint <<~SQL.squish, name: :form_941x_corrections_process_track_alignment_check
        (process_type = 'overreported_claim' AND amendment_track = 'claim')
        OR (process_type IN ('underreported', 'overreported_adjustment') AND amendment_track = 'adjustment')
      SQL
      t.check_constraint "status IN ('draft', 'reviewed', 'ready_to_file', 'filed', 'voided')",
        name: :form_941x_corrections_status_check
      t.check_constraint <<~SQL.squish, name: :form_941x_corrections_irs_disposition_check
        irs_disposition IN (
          'pending',
          'applied_as_filed',
          'partially_allowed',
          'denied',
          'withdrawn_or_resolved',
          'abandoned_unfiled'
        )
      SQL
      t.check_constraint "NOT (status = 'voided' AND irs_disposition = 'pending')",
        name: :form_941x_corrections_voided_requires_disposition_check
      t.check_constraint "irs_disposition = 'pending' OR verified_applied_deltas IS NOT NULL",
        name: :form_941x_corrections_terminal_requires_deltas_check
      t.check_constraint <<~SQL.squish, name: :form_941x_corrections_zero_delta_dispositions_check
        irs_disposition NOT IN ('denied', 'withdrawn_or_resolved', 'abandoned_unfiled')
        OR verified_applied_deltas = '{}'::jsonb
      SQL
      t.check_constraint "verified_applied_deltas IS NULL OR jsonb_typeof(verified_applied_deltas) = 'object'",
        name: :form_941x_corrections_verified_deltas_type_check
      t.check_constraint "jsonb_typeof(irs_disposition_metadata) = 'object'",
        name: :form_941x_corrections_disposition_metadata_type_check
      t.check_constraint "jsonb_typeof(line_values) = 'object'",
        name: :form_941x_corrections_line_values_type_check
      t.check_constraint "jsonb_typeof(manual_cpa_review_reasons) = 'array'",
        name: :form_941x_corrections_cpa_reasons_type_check
      t.check_constraint "jsonb_typeof(part2_certifications) = 'object'",
        name: :form_941x_corrections_part2_type_check
      t.check_constraint "jsonb_typeof(cawr_w2_certification) = 'object'",
        name: :form_941x_corrections_cawr_type_check
      t.check_constraint "external_original_reference IS NULL OR jsonb_typeof(external_original_reference) = 'object'",
        name: :form_941x_corrections_external_reference_type_check
      t.check_constraint <<~SQL.squish, name: :form_941x_corrections_recovery_kind_check
        overreporting_recovery_kind IS NULL
        OR overreporting_recovery_kind IN ('paid_refund_or_credit', 'unpaid_abatement', 'mixed_or_uncertain')
      SQL
      t.check_constraint <<~SQL.squish, name: :form_941x_corrections_schedule_b_mode_check
        schedule_b_mode IS NULL OR schedule_b_mode IN (
          'not_applicable_monthly',
          'omitted_timely_increase',
          'omitted_decrease_no_ftd_penalty',
          'reconciled_amended_schedule_b',
          'manual_cpa_schedule_b'
        )
      SQL
      t.check_constraint "paired_941x_correction_id IS NULL OR paired_941x_correction_id <> id",
        name: :form_941x_corrections_not_self_paired_check
      t.check_constraint "status <> 'ready_to_file' OR manual_cpa_review_required = false",
        name: :form_941x_corrections_ready_requires_no_cpa_review_check
    end
  end

  def add_tenant_foreign_keys
    {
      original_filing_record_id: [ :payroll_filing_records, :fk_form_941x_corrections_original_filing_tenant ],
      amendment_filing_record_id: [ :payroll_filing_records, :fk_form_941x_corrections_amendment_filing_tenant ],
      external_original_document_id: [ :client_documents, :fk_form_941x_corrections_external_document_tenant ],
      statute_extension_document_id: [ :client_documents, :fk_form_941x_corrections_statute_document_tenant ],
      paired_941x_correction_id: [ :form_941x_corrections, :fk_form_941x_corrections_paired_tenant ]
    }.each do |column, (target, name)|
      add_foreign_key :form_941x_corrections, target,
        column: [ column, :company_id ],
        primary_key: %i[id company_id],
        name: name,
        on_delete: :restrict
    end
  end

  def install_triggers
    execute <<~SQL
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
    SQL
  end

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    return unless rls_enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
