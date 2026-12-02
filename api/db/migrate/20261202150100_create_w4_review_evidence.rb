# frozen_string_literal: true

class CreateW4ReviewEvidence < ActiveRecord::Migration[8.1]
  TABLES = %i[w4_ceremony_versions employee_w4_signatures employee_tax_id_history].freeze
  UPLOAD = :employee_signed_form_uploads
  ELECTION = :employee_w4_elections
  REQUEST = :employee_change_requests
  KIND_CHECK = :employee_change_requests_kind_check
  UPLOAD_CHECK = :signed_form_uploads_target_check
  SIGNATURE_CHECK = :change_requests_w4_signature_check
  ELECTION_CHECK = :w4_elections_signature_required
  LINK_FKS = [
    [ REQUEST, :employee_w4_signatures, :employee_w4_signature_id, :fk_change_requests_w4_signature ],
    [ REQUEST, REQUEST, :supersedes_w4_request_id, :fk_change_requests_supersedes_w4 ],
    [ ELECTION, :employee_w4_signatures, :employee_w4_signature_id, :fk_w4_elections_signature ],
    [ ELECTION, REQUEST, :employee_change_request_id, :fk_w4_elections_request ],
    [ UPLOAD, REQUEST, :employee_change_request_id, :fk_signed_form_uploads_request ]
  ].freeze
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_ceremonies
    create_signatures
    create_tax_id_history
    install_protections
    add_links
    swap_pending_index
  end

  # Restoring the old shape is only safe before any W-4 evidence is created.
  def down
    raise ActiveRecord::IrreversibleMigration, "W-4 evidence and individually pending requests must be retained"
  end

  private

  def create_ceremonies
    create_table :w4_ceremony_versions do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :version, null: false
      t.text :text, null: false
      t.string :digest, null: false
      t.string :status, null: false, default: "draft"
      t.datetime :approved_at
      t.string :approval_reference
      t.datetime :created_at, null: false
      t.index %i[company_id version], unique: true
      t.index %i[id company_id digest], unique: true
      t.check_constraint "digest ~ '^[0-9a-f]{64}$'", name: :w4_ceremony_digest_check
      t.check_constraint <<~SQL.squish, name: :w4_ceremony_approval_check
        (status = 'draft' AND approved_at IS NULL AND approval_reference IS NULL)
        OR (status = 'approved' AND approved_at IS NOT NULL AND length(btrim(approval_reference)) > 0 AND approval_reference IS NOT NULL)
      SQL
    end
  end

  def create_signatures
    create_table :employee_w4_signatures do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.references :employee_account_link, null: false
      t.references :user, null: false, foreign_key: { on_delete: :restrict }
      t.integer :form_year, null: false
      t.string :form_template_sha256, null: false
      t.bigint :ceremony_version_id, null: false
      t.string :ceremony_digest, null: false
      t.jsonb :payload, null: false
      t.string :payload_sha256, null: false
      t.boolean :ssn_matched_record, null: false
      t.string :typed_name, null: false
      t.datetime :signed_at, null: false
      t.date :received_on, null: false
      t.inet :ip_address, null: false
      t.text :user_agent, null: false
      t.string :session_ref_sha256, null: false
      t.datetime :second_factor_verified_at, null: false
      t.string :auth_level, null: false, default: "second_factor"
      t.jsonb :visited_steps, null: false
      t.string :pdf_storage_key, null: false
      t.string :pdf_sha256, null: false
      t.string :renderer_version, null: false
      t.datetime :created_at, null: false
      t.index %i[id company_id], unique: true
      t.index %i[id company_id employee_id], unique: true, name: :idx_w4_signatures_same_worker_key
      t.index %i[company_id employee_id]
      t.index :pdf_storage_key, unique: true
      t.check_constraint "auth_level = 'second_factor' AND second_factor_verified_at <= signed_at", name: :w4_signature_auth_check
      t.check_constraint "ssn_matched_record", name: :w4_signature_ssn_matched_check
      t.check_constraint "pdf_storage_key !~ '://'", name: :w4_signature_pdf_key_check
      t.check_constraint <<~SQL.squish, name: :w4_signature_masked_payload_check
        jsonb_typeof(payload) = 'object'
        AND payload ?& ARRAY['ssn_last4', 'ssn_fingerprint', 'ssn_fingerprint_key_version']
        AND coalesce(payload->>'ssn_last4', '') ~ '^[0-9]{4}$'
        AND coalesce(payload->>'ssn_fingerprint', '') ~ '^[0-9a-f]{64}$'
        AND coalesce(payload->>'ssn_fingerprint_key_version', '') ~ '^[1-9][0-9]*$'
        AND NOT payload ?| ARRAY['ssn', 'ssn_encrypted', 'tin', 'tin_encrypted']
      SQL
      t.check_constraint <<~SQL.squish, name: :w4_signature_digests_check
        form_template_sha256 ~ '^[0-9a-f]{64}$' AND payload_sha256 ~ '^[0-9a-f]{64}$'
        AND pdf_sha256 ~ '^[0-9a-f]{64}$' AND session_ref_sha256 ~ '^[0-9a-f]{64}$'
      SQL
    end
    add_foreign_key :employee_w4_signatures, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id], on_delete: :restrict
    add_foreign_key :employee_w4_signatures, :employee_account_links,
      column: %i[employee_account_link_id employee_id company_id], primary_key: %i[id employee_id company_id],
      name: :fk_w4_signatures_employee_account_link, on_delete: :restrict
    add_foreign_key :employee_w4_signatures, :w4_ceremony_versions,
      column: %i[ceremony_version_id company_id ceremony_digest], primary_key: %i[id company_id digest], on_delete: :restrict
  end

  def create_tax_id_history
    create_table :employee_tax_id_history do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.string :tin_type, null: false
      t.string :tin_fingerprint, null: false
      t.integer :tin_fingerprint_key_version, null: false
      t.text :tin_encrypted, null: false
      t.datetime :recorded_at, null: false
      t.index %i[company_id employee_id tin_type tin_fingerprint_key_version tin_fingerprint], name: :idx_employee_tax_id_history_lookup
      t.check_constraint "tin_type = 'ssn' AND tin_fingerprint ~ '^[0-9a-f]{64}$' AND tin_fingerprint_key_version > 0",
        name: :employee_tax_id_history_fingerprint_check
    end
    add_foreign_key :employee_tax_id_history, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id], on_delete: :restrict
  end

  def install_protections
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_w4_evidence_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'W-4 evidence is append-only and must be retained' USING ERRCODE = 'check_violation';
      END;
      $$;
    SQL
    execute <<~SQL
      CREATE TRIGGER w4_ceremony_versions_append_only BEFORE UPDATE OR DELETE ON w4_ceremony_versions
        FOR EACH ROW EXECUTE FUNCTION prevent_w4_evidence_mutation();

      CREATE TRIGGER w4_ceremony_versions_no_truncate BEFORE TRUNCATE ON w4_ceremony_versions
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_w4_evidence_mutation();

      CREATE TRIGGER employee_w4_signatures_append_only BEFORE UPDATE OR DELETE ON employee_w4_signatures
        FOR EACH ROW EXECUTE FUNCTION prevent_w4_evidence_mutation();

      CREATE TRIGGER employee_w4_signatures_no_truncate BEFORE TRUNCATE ON employee_w4_signatures
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_w4_evidence_mutation();

      CREATE TRIGGER employee_tax_id_history_append_only BEFORE UPDATE OR DELETE ON employee_tax_id_history
        FOR EACH ROW EXECUTE FUNCTION prevent_w4_evidence_mutation();

      CREATE TRIGGER employee_tax_id_history_no_truncate BEFORE TRUNCATE ON employee_tax_id_history
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_w4_evidence_mutation();
    SQL
    TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end

  def add_links
    LINK_FKS.each do |table, referenced, column, name|
      add_column table, column, :bigint
      add_foreign_key table, referenced, column: [ column, :company_id, :employee_id ],
        primary_key: %i[id company_id employee_id], name: name, on_delete: :restrict, validate: false
    end
    add_check_constraint REQUEST, <<~SQL.squish, name: SIGNATURE_CHECK, validate: false
      (request_kind = 'w4' AND (requested_by_link_id IS NULL OR employee_w4_signature_id IS NOT NULL)
        AND supersedes_w4_request_id IS DISTINCT FROM id)
      OR (request_kind <> 'w4' AND employee_w4_signature_id IS NULL AND supersedes_w4_request_id IS NULL)
    SQL
    add_check_constraint ELECTION, "source <> 'employee_esigned' OR employee_w4_signature_id IS NOT NULL",
      name: ELECTION_CHECK, validate: false
    remove_check_constraint UPLOAD, name: UPLOAD_CHECK
    add_check_constraint UPLOAD, <<~SQL.squish, name: UPLOAD_CHECK, validate: false
      (form_kind = 'w4' AND num_nonnulls(employee_w4_election_id, employee_change_request_id) = 1 AND employee_i9_record_id IS NULL)
      OR (form_kind = 'i9' AND employee_i9_record_id IS NOT NULL AND num_nonnulls(employee_w4_election_id, employee_change_request_id) = 0)
      OR (form_kind = 'w9' AND num_nonnulls(employee_w4_election_id, employee_change_request_id, employee_i9_record_id) = 0)
    SQL
    remove_check_constraint REQUEST, name: KIND_CHECK
    add_check_constraint REQUEST, "request_kind IN ('create', 'update', 'w4')", name: KIND_CHECK, validate: false
  end

  def swap_pending_index
    remove_index REQUEST, name: :idx_employee_change_requests_one_pending
    rename_index REQUEST, :idx_employee_change_requests_pending_other, :idx_employee_change_requests_one_pending
  end
end
