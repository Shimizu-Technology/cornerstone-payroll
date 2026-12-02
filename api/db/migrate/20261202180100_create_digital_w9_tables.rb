# frozen_string_literal: true

# W9-1: Digital Form W-9 (Rev. March 2024) ceremony versions, contractor
# invites with out-of-band email binding and access log, strictly append-only
# W-9 submissions (retaining submission-specific encrypted TIN and item 2
# strikeout for full 4-year reproduction), and Cornerstone W-9 review requests.
class CreateDigitalW9Tables < ActiveRecord::Migration[8.1]
  TENANT_TABLES = %i[
    employee_w9_invites
    employee_w9_submissions
    employee_w9_review_requests
  ].freeze

  DEFERRED_FKS = [
    [ :employee_w9_submissions, :employee_tax_id_history,
      %i[employee_id company_id w9_tin_key], %i[employee_id company_id w9_tin_key], :fk_w9_submissions_tin_version ],
    [ :employee_document_requirements, :employee_w9_submissions,
      %i[employee_w9_submission_id company_id employee_id], %i[id company_id employee_id], :fk_document_requirements_w9_submission ],
    [ :employee_w9_invites, :employees, %i[employee_id company_id], %i[id company_id], :fk_w9_invites_employee ],
    [ :employee_w9_submissions, :employees, %i[employee_id company_id], %i[id company_id], :fk_w9_submissions_employee ],
    [ :employee_w9_submissions, :employee_signed_form_uploads,
      %i[signed_form_upload_id company_id employee_id upload_form_kind],
      %i[id company_id employee_id form_kind],
      :fk_w9_submissions_signed_form_upload ],
    [ :employee_w9_submissions, :w9_ceremony_versions,
      %i[ceremony_version_id ceremony_digest],
      %i[id digest],
      :fk_w9_submissions_ceremony_version ],
    [ :employee_w9_submissions, :employee_w9_invites,
      %i[invite_id company_id employee_id],
      %i[id company_id employee_id],
      :fk_w9_submissions_invite ],
    [ :employee_w9_submissions, :employee_account_links,
      %i[employee_account_link_id employee_id company_id],
      %i[id employee_id company_id],
      :fk_w9_submissions_employee_account_link ],
    [ :employee_w9_review_requests, :employees, %i[employee_id company_id], %i[id company_id], :fk_w9_review_requests_employee ],
    [ :employee_w9_review_requests, :employee_w9_submissions,
      %i[employee_w9_submission_id company_id employee_id],
      %i[id company_id employee_id],
      :fk_w9_review_requests_submission ]
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :employee_tax_id_history, :w9_tin_key, :string
    add_index :employee_tax_id_history, %i[employee_id company_id w9_tin_key], unique: true, name: :idx_w9_tin_version
    replace_history_check(w9: true)
    add_column :employee_account_links, :w9_signing_preview, :jsonb
    create_ceremony_versions
    create_invites
    create_submissions
    create_review_requests
    add_column :employee_document_requirements, :employee_w9_submission_id, :bigint
    add_deferred_foreign_keys
    install_protections
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    tables = TENANT_TABLES + [ :w9_ceremony_versions ]
    execute "LOCK TABLE #{tables.join(', ')} IN ACCESS EXCLUSIVE MODE"
    execute "LOCK TABLE employee_tax_id_history IN ACCESS EXCLUSIVE MODE"
    stored_tin_exists = connection.select_value("SELECT EXISTS (SELECT 1 FROM employee_tax_id_history WHERE w9_tin_key IS NOT NULL)")
    if stored_tin_exists || tables.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration, "W-9 records must be retained. Switch off Digital W-9 and roll back the application code."
    end

    remove_column :employee_account_links, :w9_signing_preview
    remove_column :employee_document_requirements, :employee_w9_submission_id
    drop_table :employee_w9_review_requests
    drop_table :employee_w9_submissions
    drop_table :employee_w9_invites
    drop_table :w9_ceremony_versions
    execute "DROP FUNCTION IF EXISTS prevent_w9_evidence_mutation()"
    replace_history_check(w9: false)
    execute "DROP POLICY IF EXISTS company_select ON employee_tax_id_history"
    execute "DROP POLICY IF EXISTS company_insert ON employee_tax_id_history"
    remove_column :employee_tax_id_history, :w9_tin_key
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'employee_tax_id_history', NULL, NULL, false)"
  end

  private

  def replace_history_check(w9:)
    w4 = "tin_type = 'ssn'"
    types = w9 ? "((w9_tin_key IS NULL AND #{w4}) OR (w9_tin_key IS NOT NULL AND tin_type IN ('ssn', 'ein', 'itin') AND w9_tin_key = tin_type || ':' || tin_fingerprint_key_version || ':' || tin_fingerprint))" : w4
    name = :employee_tax_id_history_fingerprint_check
    remove_check_constraint :employee_tax_id_history, name: name
    add_check_constraint :employee_tax_id_history,
      "#{types} AND tin_fingerprint ~ '^[0-9a-f]{64}$' AND tin_fingerprint_key_version > 0", name: name
  end

  def create_ceremony_versions
    create_table :w9_ceremony_versions do |t|
      t.string :version, null: false
      t.string :form_revision, null: false, default: "2024-03"
      t.text :certification_text, null: false
      t.text :program_notice, null: false
      t.string :digest, null: false
      t.string :status, null: false, default: "draft"
      t.datetime :approved_at
      t.string :approval_reference
      t.datetime :drt_confirmed_at
      t.string :drt_confirmation_reference
      t.datetime :created_at, null: false

      t.index :version, unique: true
      t.index %i[id digest], unique: true
      t.check_constraint "digest ~ '^[0-9a-f]{64}$'", name: :w9_ceremony_digest_check
      t.check_constraint <<~SQL.squish, name: :w9_ceremony_approval_check
        (status = 'draft' AND approved_at IS NULL AND approval_reference IS NULL)
        OR (status = 'approved' AND approved_at IS NOT NULL AND approval_reference IS NOT NULL AND length(btrim(approval_reference)) > 0)
      SQL
      t.check_constraint <<~SQL.squish, name: :w9_ceremony_drt_check
        (drt_confirmed_at IS NULL AND drt_confirmation_reference IS NULL)
        OR (drt_confirmed_at IS NOT NULL AND drt_confirmation_reference IS NOT NULL AND length(btrim(drt_confirmation_reference)) > 0)
      SQL
    end
  end

  def create_invites
    create_table :employee_w9_invites do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.references :invited_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :recipient_email, null: false
      t.datetime :email_binding_confirmed_at, null: false
      t.references :email_binding_confirmed_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :token_digest, null: false
      t.string :otp_digest
      t.datetime :otp_sent_at
      t.datetime :otp_expires_at
      t.integer :otp_attempts, null: false, default: 0
      t.datetime :otp_verified_at
      t.jsonb :w9_signing_preview
      t.string :otp_session_digest
      t.jsonb :access_events, null: false, default: []
      t.string :status, null: false, default: "pending"
      t.datetime :expires_at, null: false
      t.datetime :completed_at
      t.datetime :revoked_at
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_w9_invites_tenant_key
      t.index %i[id company_id employee_id], unique: true, name: :idx_w9_invites_same_worker_key
      t.index :token_digest, unique: true
      t.index :otp_session_digest, unique: true, where: "otp_session_digest IS NOT NULL"
      t.index %i[company_id employee_id created_at], name: :idx_w9_invites_employee_created
      t.check_constraint "status IN ('pending', 'completed', 'revoked', 'expired')", name: :w9_invites_status_check
      t.check_constraint "token_digest ~ '^[0-9a-f]{64}$'", name: :w9_invites_token_digest_check
      t.check_constraint "otp_digest IS NULL OR otp_digest ~ '^[0-9a-f]{64}$'", name: :w9_invites_otp_digest_check
      t.check_constraint "otp_session_digest IS NULL OR otp_session_digest ~ '^[0-9a-f]{64}$'", name: :w9_invites_session_digest_check
      t.check_constraint "otp_attempts >= 0 AND otp_attempts <= 5", name: :w9_invites_otp_attempts_check
      t.check_constraint "jsonb_typeof(access_events) = 'array'", name: :w9_invites_access_events_check
    end
  end

  def create_submissions
    create_table :employee_w9_submissions do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.string :source, null: false
      t.string :form_revision, null: false, default: "2024-03"
      t.bigint :signed_form_upload_id
      t.string :upload_form_kind
      t.bigint :ceremony_version_id
      t.string :ceremony_digest
      t.bigint :invite_id
      t.bigint :employee_account_link_id
      t.jsonb :payload, null: false
      t.string :payload_sha256, null: false
      t.string :w9_tin_key
      t.text :requester_text
      t.string :typed_name
      t.string :signer_title
      t.datetime :signed_at
      t.date :received_on, null: false
      t.inet :ip_address
      t.text :user_agent
      t.string :session_ref_sha256
      t.string :auth_method
      t.datetime :verified_at
      t.jsonb :access_events, null: false, default: []
      t.string :pdf_storage_key
      t.string :pdf_sha256
      t.string :renderer_version
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_w9_submissions_tenant_key
      t.index %i[id company_id employee_id], unique: true, name: :idx_w9_submissions_same_worker_key
      t.index :pdf_storage_key, unique: true, where: "pdf_storage_key IS NOT NULL"
      t.index %i[company_id employee_id created_at], name: :idx_w9_submissions_employee_created

      t.check_constraint "source IN ('contractor_esigned', 'paper_upload')", name: :w9_submissions_source_check
      t.check_constraint <<~SQL.squish, name: :w9_submissions_upload_kind_check
        (signed_form_upload_id IS NULL AND upload_form_kind IS NULL)
        OR (signed_form_upload_id IS NOT NULL AND upload_form_kind IS NOT NULL AND upload_form_kind = 'w9')
      SQL
      t.check_constraint <<~SQL.squish, name: :w9_submissions_masked_payload_check
        jsonb_typeof(payload) = 'object'
        AND NOT payload ?| ARRAY['ssn', 'ssn_encrypted', 'ein', 'itin', 'tin', 'tin_encrypted', 'raw_tin']
      SQL
      t.check_constraint "payload_sha256 ~ '^[0-9a-f]{64}$'", name: :w9_submissions_payload_sha256_check
      t.check_constraint "jsonb_typeof(access_events) = 'array'", name: :w9_submissions_access_events_check
      t.check_constraint "pdf_storage_key IS NULL OR pdf_storage_key !~ '://'", name: :w9_submissions_pdf_key_check
      t.check_constraint "pdf_sha256 IS NULL OR pdf_sha256 ~ '^[0-9a-f]{64}$'", name: :w9_submissions_pdf_sha256_check
      t.check_constraint "session_ref_sha256 IS NULL OR session_ref_sha256 ~ '^[0-9a-f]{64}$'", name: :w9_submissions_session_ref_check
      t.check_constraint "auth_method IS NULL OR auth_method IN ('invite_email_otp', 'portal_step_up')", name: :w9_submissions_auth_method_check
      t.check_constraint <<~SQL.squish, name: :w9_submissions_source_fields_check
        (
          source = 'paper_upload'
          AND signed_form_upload_id IS NOT NULL
          AND upload_form_kind IS NOT NULL AND upload_form_kind = 'w9'
          AND ceremony_version_id IS NULL
          AND ceremony_digest IS NULL
          AND invite_id IS NULL
          AND employee_account_link_id IS NULL
          AND w9_tin_key IS NULL
          AND pdf_storage_key IS NULL
          AND pdf_sha256 IS NULL
        )
        OR (
          source = 'contractor_esigned'
          AND signed_form_upload_id IS NULL
          AND upload_form_kind IS NULL
          AND ceremony_version_id IS NOT NULL
          AND ceremony_digest IS NOT NULL
          AND num_nonnulls(invite_id, employee_account_link_id) = 1
          AND typed_name IS NOT NULL
          AND signed_at IS NOT NULL
          AND ip_address IS NOT NULL
          AND user_agent IS NOT NULL
          AND session_ref_sha256 IS NOT NULL
          AND auth_method IS NOT NULL
          AND verified_at IS NOT NULL
          AND verified_at <= signed_at
          AND pdf_storage_key IS NOT NULL
          AND pdf_sha256 IS NOT NULL
          AND renderer_version IS NOT NULL
          AND requester_text IS NOT NULL
          AND payload->>'tin_type' IS NOT NULL
          AND payload->>'tin_type' IN ('ssn', 'ein', 'itin', 'applied_for')
          AND (
            (
              payload->>'tin_type' = 'applied_for'
              AND w9_tin_key IS NULL
              AND payload->>'tin_last4' IS NULL
              AND payload->>'tin_fingerprint' IS NULL
            )
            OR (
              payload->>'tin_type' IN ('ssn', 'ein', 'itin')
              AND w9_tin_key IS NOT NULL
              AND w9_tin_key = concat_ws(':', payload->>'tin_type', payload->>'tin_fingerprint_key_version', payload->>'tin_fingerprint')
              AND coalesce(payload->>'tin_last4', '') ~ '^[0-9]{4}$'
              AND coalesce(payload->>'tin_fingerprint', '') ~ '^[0-9a-f]{64}$'
              AND coalesce(payload->>'tin_fingerprint_key_version', '') ~ '^[1-9][0-9]*$'
            )
          )
        )
      SQL
    end
  end

  def create_review_requests
    create_table :employee_w9_review_requests do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.bigint :employee_w9_submission_id, null: false
      t.string :status, null: false, default: "pending"
      t.references :reviewed_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :reviewed_at
      t.string :review_reason_code
      t.text :review_notes
      t.datetime :applied_at
      t.date :tin_follow_up_due_on
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_w9_review_requests_tenant_key
      t.index %i[company_id status created_at], name: :idx_w9_review_requests_company_status
      t.check_constraint "status IN ('pending', 'applied', 'applied_for_pending_tin', 'rejected', 'superseded')",
        name: :w9_review_requests_status_check
      t.check_constraint <<~SQL.squish, name: :w9_review_requests_reason_check
        review_reason_code IS NULL OR review_reason_code IN (
          'tin_mismatch', 'incomplete_or_illegible', 'foreign_payee_w8_required',
          'identity_doubt', 'payee_says_false', 'other'
        )
      SQL
      t.check_constraint "review_notes IS NULL OR char_length(review_notes) <= 500",
        name: :w9_review_requests_notes_length_check
    end
  end

  def add_deferred_foreign_keys
    DEFERRED_FKS.each do |table, referenced, column, primary_key, name|
      add_foreign_key table, referenced,
        column: column, primary_key: primary_key, name: name, on_delete: :restrict, validate: false
    end
  end

  def install_protections
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'employee_tax_id_history', NULL, NULL, false)"
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_w9_evidence_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'W-9 evidence is append-only and must be retained' USING ERRCODE = 'check_violation';
      END;
      $$;
    SQL

    execute <<~SQL
      CREATE TRIGGER w9_ceremony_versions_append_only BEFORE UPDATE OR DELETE ON w9_ceremony_versions
        FOR EACH ROW EXECUTE FUNCTION prevent_w9_evidence_mutation();

      CREATE TRIGGER w9_ceremony_versions_no_truncate BEFORE TRUNCATE ON w9_ceremony_versions
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_w9_evidence_mutation();

      CREATE TRIGGER employee_w9_submissions_append_only BEFORE UPDATE OR DELETE ON employee_w9_submissions
        FOR EACH ROW EXECUTE FUNCTION prevent_w9_evidence_mutation();

      CREATE TRIGGER employee_w9_submissions_no_truncate BEFORE TRUNCATE ON employee_w9_submissions
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_w9_evidence_mutation();
    SQL

    TENANT_TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
