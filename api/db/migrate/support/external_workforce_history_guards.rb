# frozen_string_literal: true

# External workforce history snapshot (p3.12, #885). Snapshot records are the
# original evidence from the external workforce app (AIRE): append-only, with
# a database-checked SHA-256 over their stored canonical bytes. A snapshot's
# identity and declared manifest never change; only its status moves forward
# (a failed attempt may resume). Identity mappings keep operator decisions:
# once an operator records a disposition, no system refresh can overwrite it.
module ExternalWorkforceHistoryGuards
  SNAPSHOT_TABLES = %w[external_workforce_snapshots external_workforce_snapshot_records].freeze
  MAPPING_TABLES = %w[external_workforce_identity_mappings].freeze
  TABLES = (MAPPING_TABLES + SNAPSHOT_TABLES.reverse).freeze

  # Runs before any destructive step of a rollback, so a database holding
  # snapshot evidence keeps its full schema and only application code rolls
  # back. Expects the caller's lock_timeout and row_security settings. Tables
  # an earlier rollback already removed are skipped.
  def self.refuse_retained_evidence!(connection, tables = TABLES)
    present = tables.select { |table| connection.table_exists?(table) }
    return if present.empty?

    connection.execute("LOCK TABLE #{present.join(', ')} IN ACCESS EXCLUSIVE MODE")
    retained = present.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
    return unless retained

    raise ActiveRecord::IrreversibleMigration,
      "External workforce history evidence must be retained. Roll back application code instead."
  end

  def self.snapshot_schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_external_workforce_snapshots() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'External workforce snapshots are retained evidence and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_system, NEW.snapshot_key, NEW.contract_version, NEW.bundle_sha256,
            NEW.manifest_canonical, NEW.manifest_sha256, NEW.expected_record_count, NEW.started_by_user_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_system, OLD.snapshot_key, OLD.contract_version, OLD.bundle_sha256,
            OLD.manifest_canonical, OLD.manifest_sha256, OLD.expected_record_count, OLD.started_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'External workforce snapshot identity and manifest are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NOT (
          (OLD.status = 'in_progress' AND NEW.status IN ('in_progress', 'completed', 'failed')) OR
          (OLD.status = 'failed' AND NEW.status IN ('failed', 'in_progress')) OR
          (OLD.status = 'completed' AND NEW.status IN ('completed', 'verified')) OR
          (OLD.status = 'verified' AND NEW.status = 'verified')
        ) THEN
          RAISE EXCEPTION 'External workforce snapshot cannot move from % to %', OLD.status, NEW.status
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.completed_at IS NOT NULL AND NEW.completed_at IS DISTINCT FROM OLD.completed_at THEN
          RAISE EXCEPTION 'External workforce snapshot completion time is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_snapshots_lifecycle ON external_workforce_snapshots;
      CREATE TRIGGER external_workforce_snapshots_lifecycle
        BEFORE UPDATE OR DELETE ON external_workforce_snapshots
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_snapshots();

      DROP TRIGGER IF EXISTS external_workforce_snapshots_no_truncate ON external_workforce_snapshots;
      CREATE TRIGGER external_workforce_snapshots_no_truncate
        BEFORE TRUNCATE ON external_workforce_snapshots
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_snapshots();

      CREATE OR REPLACE FUNCTION protect_external_workforce_snapshot_records() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'External workforce snapshot records are append-only original evidence'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_snapshot_records_append_only ON external_workforce_snapshot_records;
      CREATE TRIGGER external_workforce_snapshot_records_append_only
        BEFORE UPDATE OR DELETE ON external_workforce_snapshot_records
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_snapshot_records();

      DROP TRIGGER IF EXISTS external_workforce_snapshot_records_no_truncate ON external_workforce_snapshot_records;
      CREATE TRIGGER external_workforce_snapshot_records_no_truncate
        BEFORE TRUNCATE ON external_workforce_snapshot_records
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_snapshot_records();

      -- A record joins only a snapshot that is still being ingested, so a
      -- completed or verified inventory cannot grow after its checksum check.
      -- FOR SHARE conflicts with the status update, so completion waits for
      -- (or is waited on by) any concurrent insert.
      CREATE OR REPLACE FUNCTION require_open_external_workforce_snapshot() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        PERFORM 1 FROM external_workforce_snapshots s
          WHERE s.id = NEW.snapshot_id AND s.company_id = NEW.company_id AND s.status = 'in_progress'
          FOR SHARE;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'External workforce snapshot records can be added only while the snapshot is in progress'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_snapshot_records_open_snapshot ON external_workforce_snapshot_records;
      CREATE TRIGGER external_workforce_snapshot_records_open_snapshot
        BEFORE INSERT ON external_workforce_snapshot_records
        FOR EACH ROW EXECUTE FUNCTION require_open_external_workforce_snapshot();
    SQL
  end

  def self.mapping_schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_external_workforce_identity_mappings() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'External workforce identity mappings are retained evidence and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_system, NEW.source_worker_id, NEW.snapshot_id, NEW.worker_record_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_system, OLD.source_worker_id, OLD.snapshot_id, OLD.worker_record_id, OLD.created_at) THEN
          RAISE EXCEPTION 'External workforce identity mapping source identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.disposition_source = 'operator' AND NEW.disposition_source <> 'operator' THEN
          RAISE EXCEPTION 'An operator identity decision cannot be replaced by a system proposal'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_identity_mappings_lifecycle ON external_workforce_identity_mappings;
      CREATE TRIGGER external_workforce_identity_mappings_lifecycle
        BEFORE UPDATE OR DELETE ON external_workforce_identity_mappings
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_identity_mappings();

      DROP TRIGGER IF EXISTS external_workforce_identity_mappings_no_truncate ON external_workforce_identity_mappings;
      CREATE TRIGGER external_workforce_identity_mappings_no_truncate
        BEFORE TRUNCATE ON external_workforce_identity_mappings
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_identity_mappings();
    SQL
  end

  def self.schema_sql
    snapshot_schema_sql + mapping_schema_sql
  end
end
