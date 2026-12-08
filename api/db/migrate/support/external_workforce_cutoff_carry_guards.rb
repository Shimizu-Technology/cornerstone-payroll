# frozen_string_literal: true

# Carrying AIRE's cutoff history and acknowledgments into native timekeeping
# (p3.15, #888). A carry run is an append-only receipt. The per-source-record
# ledger keeps what became of every source record: once a record is carried or
# skipped by rule, nothing about it changes again, so a rerun can never
# rewrite what an earlier run recorded. Only an unresolved record (an unmapped
# actor, an unmapped pay period) can later move to carried or skipped.
module ExternalWorkforceCutoffCarryGuards
  TABLES = %w[external_workforce_cutoff_carry_records external_workforce_cutoff_carry_runs].freeze

  # Runs before any destructive step of a rollback, so a database holding carry
  # evidence keeps its full schema and only application code rolls back.
  # Expects the caller's lock_timeout and row_security settings.
  def self.refuse_retained_evidence!(connection)
    present = TABLES.select { |table| connection.table_exists?(table) }
    return if present.empty?

    connection.execute("LOCK TABLE #{present.join(', ')} IN ACCESS EXCLUSIVE MODE")
    retained = present.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
    return unless retained

    raise ActiveRecord::IrreversibleMigration,
      "External workforce cutoff carry evidence must be retained. Roll back application code instead."
  end

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_external_workforce_cutoff_carry_runs() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'External workforce cutoff carry runs are append-only receipts'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_cutoff_carry_runs_append_only ON external_workforce_cutoff_carry_runs;
      CREATE TRIGGER external_workforce_cutoff_carry_runs_append_only
        BEFORE UPDATE OR DELETE ON external_workforce_cutoff_carry_runs
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_cutoff_carry_runs();

      DROP TRIGGER IF EXISTS external_workforce_cutoff_carry_runs_no_truncate ON external_workforce_cutoff_carry_runs;
      CREATE TRIGGER external_workforce_cutoff_carry_runs_no_truncate
        BEFORE TRUNCATE ON external_workforce_cutoff_carry_runs
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_cutoff_carry_runs();

      CREATE OR REPLACE FUNCTION protect_external_workforce_cutoff_carry_records() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'External workforce cutoff carry records are retained evidence and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_system, NEW.record_type, NEW.source_id, NEW.payload_sha256,
            NEW.snapshot_id, NEW.snapshot_record_id, NEW.first_run_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_system, OLD.record_type, OLD.source_id, OLD.payload_sha256,
            OLD.snapshot_id, OLD.snapshot_record_id, OLD.first_run_id, OLD.created_at) THEN
          RAISE EXCEPTION 'External workforce cutoff carry record source identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.disposition <> 'unresolved' AND
           (NEW.disposition, NEW.reason_code, NEW.reason_detail, NEW.pay_period_id, NEW.native_type, NEW.native_id,
            NEW.notice_version, NEW.notice_digest)
           IS DISTINCT FROM
           (OLD.disposition, OLD.reason_code, OLD.reason_detail, OLD.pay_period_id, OLD.native_type, OLD.native_id,
            OLD.notice_version, OLD.notice_digest) THEN
          RAISE EXCEPTION 'A carried or skipped cutoff carry record cannot change'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_cutoff_carry_records_lifecycle ON external_workforce_cutoff_carry_records;
      CREATE TRIGGER external_workforce_cutoff_carry_records_lifecycle
        BEFORE UPDATE OR DELETE ON external_workforce_cutoff_carry_records
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_cutoff_carry_records();

      DROP TRIGGER IF EXISTS external_workforce_cutoff_carry_records_no_truncate ON external_workforce_cutoff_carry_records;
      CREATE TRIGGER external_workforce_cutoff_carry_records_no_truncate
        BEFORE TRUNCATE ON external_workforce_cutoff_carry_records
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_cutoff_carry_records();
    SQL
  end
end
