# frozen_string_literal: true

# W4-2c: append-only private-bucket storage metadata for supplemental scans and
# PDFs of signed paper W-4, I-9, and (in W9-1) W-9 originals while the employer
# retains the physical paper original.
class CreateEmployeeSignedFormUploads < ActiveRecord::Migration[8.1]
  TABLE = :employee_signed_form_uploads

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_index :employee_w4_elections, %i[id company_id employee_id],
      unique: true, name: "idx_employee_w4_elections_same_worker_key"
    add_index :employee_i9_records, %i[id company_id employee_id],
      unique: true, name: "idx_employee_i9_records_same_worker_key"

    create_table TABLE do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :employee_id, null: false
      t.string :form_kind, null: false
      t.bigint :employee_w4_election_id
      t.bigint :employee_i9_record_id
      t.bigint :replaces_upload_id
      t.references :uploaded_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.date :received_on, null: false
      t.integer :form_year
      t.datetime :legibility_confirmed_at, null: false
      t.string :original_filename, null: false
      t.string :content_type, null: false
      t.bigint :byte_size, null: false
      t.string :sha256, null: false
      t.string :storage_key, null: false
      t.string :scan_status, null: false, default: "not_scanned"
      t.text :notes
      t.timestamps

      t.index %i[id company_id], unique: true, name: "idx_signed_form_uploads_tenant_key"
      t.index %i[id company_id employee_id], unique: true, name: "idx_signed_form_uploads_same_worker_key"
      t.index %i[id company_id employee_id form_kind], unique: true, name: "idx_signed_form_uploads_same_worker_kind_key"
      t.index :storage_key, unique: true
      t.index %i[company_id employee_id form_kind created_at], name: "idx_signed_form_uploads_employee_form_created"
      t.index %i[company_id employee_w4_election_id],
        where: "employee_w4_election_id IS NOT NULL",
        name: "idx_signed_form_uploads_w4_election"
      t.index %i[company_id employee_i9_record_id],
        where: "employee_i9_record_id IS NOT NULL",
        name: "idx_signed_form_uploads_i9_record"
      t.index %i[company_id employee_w4_election_id sha256],
        unique: true,
        where: "employee_w4_election_id IS NOT NULL",
        name: "idx_signed_form_uploads_w4_unique_sha256"
      t.index %i[company_id employee_i9_record_id sha256],
        unique: true,
        where: "employee_i9_record_id IS NOT NULL",
        name: "idx_signed_form_uploads_i9_unique_sha256"
      t.index :replaces_upload_id, where: "replaces_upload_id IS NOT NULL"

      t.check_constraint "form_kind IN ('w4', 'w9', 'i9')", name: "signed_form_uploads_form_kind_check"
      t.check_constraint <<~SQL.squish, name: "signed_form_uploads_target_check"
        (form_kind = 'w4' AND employee_w4_election_id IS NOT NULL AND employee_i9_record_id IS NULL)
        OR (form_kind = 'i9' AND employee_i9_record_id IS NOT NULL AND employee_w4_election_id IS NULL)
        OR (form_kind = 'w9' AND employee_w4_election_id IS NULL AND employee_i9_record_id IS NULL)
      SQL
      t.check_constraint "form_year IS NULL OR (form_kind = 'w4' AND form_year >= 1987)", name: "signed_form_uploads_form_year_check"
      t.check_constraint "replaces_upload_id IS NULL OR replaces_upload_id <> id", name: "signed_form_uploads_replaces_distinct_check"
      t.check_constraint "content_type IN ('application/pdf', 'image/png', 'image/jpeg', 'image/webp')",
        name: "signed_form_uploads_content_type_check"
      t.check_constraint "byte_size > 0 AND byte_size <= 10485760", name: "signed_form_uploads_byte_size_check"
      t.check_constraint "sha256 ~ '^[0-9a-f]{64}$'", name: "signed_form_uploads_sha256_check"
      t.check_constraint "storage_key !~ '://'", name: "signed_form_uploads_storage_key_not_url_check"
      t.check_constraint "scan_status IN ('not_scanned', 'pending', 'clean', 'infected', 'error')",
        name: "signed_form_uploads_scan_status_check"
      t.check_constraint "notes IS NULL OR char_length(notes) <= 500", name: "signed_form_uploads_notes_length_check"
    end

    add_foreign_key TABLE, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id], on_delete: :restrict
    add_foreign_key TABLE, :employee_w4_elections,
      column: %i[employee_w4_election_id company_id employee_id], primary_key: %i[id company_id employee_id], on_delete: :restrict
    add_foreign_key TABLE, :employee_i9_records,
      column: %i[employee_i9_record_id company_id employee_id], primary_key: %i[id company_id employee_id], on_delete: :restrict
    add_foreign_key TABLE, TABLE,
      column: %i[replaces_upload_id company_id employee_id form_kind], primary_key: %i[id company_id employee_id form_kind], on_delete: :restrict

    execute <<~SQL
      CREATE OR REPLACE FUNCTION prevent_employee_signed_form_upload_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Signed form uploads are append-only and must be retained' USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS employee_signed_form_uploads_append_only ON employee_signed_form_uploads;
      CREATE TRIGGER employee_signed_form_uploads_append_only BEFORE UPDATE OR DELETE ON employee_signed_form_uploads
        FOR EACH ROW EXECUTE FUNCTION prevent_employee_signed_form_upload_mutation();

      DROP TRIGGER IF EXISTS employee_signed_form_uploads_no_truncate ON employee_signed_form_uploads;
      CREATE TRIGGER employee_signed_form_uploads_no_truncate BEFORE TRUNCATE ON employee_signed_form_uploads
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_employee_signed_form_upload_mutation();
    SQL

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table TABLE
    execute "DROP FUNCTION IF EXISTS prevent_employee_signed_form_upload_mutation()"
    remove_index :employee_i9_records, name: "idx_employee_i9_records_same_worker_key"
    remove_index :employee_w4_elections, name: "idx_employee_w4_elections_same_worker_key"
  end
end
