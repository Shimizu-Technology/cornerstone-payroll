# frozen_string_literal: true

require_relative "support/external_workforce_history_guards"

# External workforce history snapshot (p3.12, #885). A snapshot is one
# operator-run import of the external workforce app's records under a stable
# key. Each record keeps its source type, source ID and exact canonical JSON
# bytes, and the database refuses a row whose SHA-256 does not match those
# bytes. Records are append-only; a snapshot's manifest never changes.
class CreateExternalWorkforceSnapshots < ActiveRecord::Migration[8.1]
  SHA256_FORMAT = "'^[0-9a-f]{64}$'"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :external_workforce_snapshots do |t|
      t.bigint :company_id, null: false
      t.string :source_system, null: false
      t.string :snapshot_key, null: false
      t.integer :contract_version, null: false
      t.string :bundle_sha256, null: false
      t.text :manifest_canonical, null: false
      t.string :manifest_sha256, null: false
      t.integer :expected_record_count, null: false
      t.string :status, null: false, default: "in_progress"
      t.integer :attempt_count, null: false, default: 1
      t.bigint :started_by_user_id, null: false
      t.datetime :last_attempt_at, null: false
      t.datetime :completed_at
      t.datetime :failed_at
      t.string :failure_code
      t.text :failure_detail
      t.datetime :verified_at
      t.bigint :verified_by_user_id
      t.timestamps

      t.index %i[company_id source_system snapshot_key], unique: true, name: :idx_ext_workforce_snapshots_key
      t.index %i[id company_id source_system], unique: true, name: :idx_ext_workforce_snapshots_identity
      t.index %i[company_id created_at], name: :idx_ext_workforce_snapshots_company_time
      t.index :started_by_user_id, name: :idx_ext_workforce_snapshots_started_by
      t.index :verified_by_user_id, where: "verified_by_user_id IS NOT NULL", name: :idx_ext_workforce_snapshots_verified_by

      t.check_constraint "source_system IN ('aire')", name: :ext_workforce_snapshots_source_check
      t.check_constraint "snapshot_key ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{2,119}$'", name: :ext_workforce_snapshots_key_check
      t.check_constraint "contract_version = 1", name: :ext_workforce_snapshots_contract_check
      t.check_constraint "bundle_sha256 ~ #{SHA256_FORMAT}", name: :ext_workforce_snapshots_bundle_sha_check
      t.check_constraint "manifest_sha256 = encode(sha256(convert_to(manifest_canonical, 'UTF8')), 'hex')",
        name: :ext_workforce_snapshots_manifest_sha_check
      t.check_constraint "jsonb_typeof(manifest_canonical::jsonb) = 'object'", name: :ext_workforce_snapshots_manifest_json_check
      t.check_constraint "expected_record_count >= 0", name: :ext_workforce_snapshots_expected_count_check
      t.check_constraint "attempt_count >= 1", name: :ext_workforce_snapshots_attempt_check
      t.check_constraint "status IN ('in_progress', 'completed', 'failed', 'verified')", name: :ext_workforce_snapshots_status_check
      t.check_constraint "status NOT IN ('completed', 'verified') OR completed_at IS NOT NULL",
        name: :ext_workforce_snapshots_completed_check
      t.check_constraint "status <> 'failed' OR (failed_at IS NOT NULL AND failure_code IS NOT NULL)",
        name: :ext_workforce_snapshots_failed_check
      t.check_constraint "status <> 'verified' OR (verified_at IS NOT NULL AND verified_by_user_id IS NOT NULL)",
        name: :ext_workforce_snapshots_verified_check
      t.check_constraint "failure_code IS NULL OR failure_code ~ '^[a-z][a-z0-9_]{1,63}$'", name: :ext_workforce_snapshots_failure_code_check
    end

    add_foreign_key :external_workforce_snapshots, :companies, on_delete: :restrict
    add_foreign_key :external_workforce_snapshots, :users, column: :started_by_user_id, on_delete: :restrict
    add_foreign_key :external_workforce_snapshots, :users, column: :verified_by_user_id, on_delete: :restrict

    create_table :external_workforce_snapshot_records do |t|
      t.bigint :company_id, null: false
      t.bigint :snapshot_id, null: false
      t.string :source_system, null: false
      t.string :record_type, null: false
      t.string :source_id, null: false
      t.text :canonical_payload, null: false
      t.string :payload_sha256, null: false
      t.integer :payload_bytesize, null: false
      t.integer :chunk_index, null: false
      t.datetime :created_at, null: false

      t.index %i[snapshot_id record_type source_id], unique: true, name: :idx_ext_workforce_records_source
      t.index %i[id company_id], unique: true, name: :idx_ext_workforce_records_identity
      t.index %i[company_id source_system record_type source_id], name: :idx_ext_workforce_records_lookup
      t.index %i[snapshot_id chunk_index], name: :idx_ext_workforce_records_chunk

      t.check_constraint "source_system IN ('aire')", name: :ext_workforce_records_source_check
      t.check_constraint "record_type ~ '^[a-z][a-z0-9_]{1,63}$'", name: :ext_workforce_records_type_check
      t.check_constraint "source_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'", name: :ext_workforce_records_source_id_check
      t.check_constraint "payload_sha256 = encode(sha256(convert_to(canonical_payload, 'UTF8')), 'hex')",
        name: :ext_workforce_records_payload_sha_check
      t.check_constraint "payload_bytesize = octet_length(canonical_payload)", name: :ext_workforce_records_bytesize_check
      t.check_constraint "jsonb_typeof(canonical_payload::jsonb) = 'object'", name: :ext_workforce_records_payload_json_check
      t.check_constraint "chunk_index >= 0", name: :ext_workforce_records_chunk_check
    end

    add_foreign_key :external_workforce_snapshot_records, :companies, on_delete: :restrict
    add_foreign_key :external_workforce_snapshot_records, :external_workforce_snapshots,
      column: %i[snapshot_id company_id source_system], primary_key: %i[id company_id source_system],
      name: :fk_ext_workforce_records_snapshot, on_delete: :restrict

    execute ExternalWorkforceHistoryGuards.snapshot_schema_sql
    install_rls_policies(ExternalWorkforceHistoryGuards::SNAPSHOT_TABLES)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    ExternalWorkforceHistoryGuards.refuse_retained_evidence!(connection)

    # Dropping a table drops its triggers, constraints and RLS policies.
    drop_table :external_workforce_snapshot_records
    drop_table :external_workforce_snapshots
    execute "DROP FUNCTION IF EXISTS require_open_external_workforce_snapshot()"
    execute "DROP FUNCTION IF EXISTS protect_external_workforce_snapshot_records()"
    execute "DROP FUNCTION IF EXISTS protect_external_workforce_snapshots()"
  end

  private

  def install_rls_policies(tables)
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    tables.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
