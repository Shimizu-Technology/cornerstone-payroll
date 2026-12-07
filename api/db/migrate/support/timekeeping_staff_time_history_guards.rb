# frozen_string_literal: true

# Retention guards for imported Cornerstone Tax staff time history (p2.06).
# Installed by the migration and re-installed on every schema load through
# DatabaseIntegrity.snapshot_sql.
#
# Entry revisions, saved-export snapshots and practice references are the
# evidence of what Tax recorded: rows are only ever added. A later correction
# arrives as a new revision next to the earlier one. Imports and
# reconciliation items keep their identity and are never deleted; only their
# progress, counts and disposition change. Once an import has finished or been
# stopped, and once an item has been resolved, the row is frozen as decided.
module TimekeepingStaffTimeHistoryGuards
  EVIDENCE_TABLES = %w[
    timekeeping_history_entry_revisions
    timekeeping_history_exports
    timekeeping_history_practice_references
  ].freeze

  def self.schema_sql
    evidence_triggers = EVIDENCE_TABLES.map do |table|
      <<~SQL
        DROP TRIGGER IF EXISTS #{table}_append_only ON #{table};
        CREATE TRIGGER #{table}_append_only
          BEFORE UPDATE OR DELETE ON #{table}
          FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_history_evidence_mutation();

        DROP TRIGGER IF EXISTS #{table}_no_truncate ON #{table};
        CREATE TRIGGER #{table}_no_truncate
          BEFORE TRUNCATE ON #{table}
          FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_history_evidence_mutation();
      SQL
    end.join("\n")

    <<~SQL
      CREATE OR REPLACE FUNCTION prevent_timekeeping_history_evidence_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Imported staff time history is append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      #{evidence_triggers}
      CREATE OR REPLACE FUNCTION protect_timekeeping_history_import_identity() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Staff time history imports are retained and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_instance, NEW.export_id, NEW.manifest_checksum, NEW.manifest, NEW.chunk_count,
            NEW.range_start, NEW.range_end, NEW.started_by_user_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_instance, OLD.export_id, OLD.manifest_checksum, OLD.manifest, OLD.chunk_count,
            OLD.range_start, OLD.range_end, OLD.started_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Staff time history import identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status <> 'in_progress' AND NEW.status IS DISTINCT FROM OLD.status THEN
          RAISE EXCEPTION 'A finished or stopped staff time history import cannot be reopened'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.next_chunk < OLD.next_chunk THEN
          RAISE EXCEPTION 'Staff time history import cursor only moves forward'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status <> 'in_progress' THEN
          RAISE EXCEPTION 'A finished or stopped staff time history import is frozen and cannot be changed'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_history_imports_identity ON timekeeping_history_imports;
      CREATE TRIGGER timekeeping_history_imports_identity
        BEFORE UPDATE OR DELETE ON timekeeping_history_imports
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_history_import_identity();

      DROP TRIGGER IF EXISTS timekeeping_history_imports_no_truncate ON timekeeping_history_imports;
      CREATE TRIGGER timekeeping_history_imports_no_truncate
        BEFORE TRUNCATE ON timekeeping_history_imports
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_history_import_identity();

      CREATE OR REPLACE FUNCTION protect_timekeeping_history_item_identity() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Staff time reconciliation items are retained and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_instance, NEW.kind, NEW.subject_key, NEW.first_import_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_instance, OLD.kind, OLD.subject_key, OLD.first_import_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Staff time reconciliation item identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'resolved' AND
           (NEW.status, NEW.disposition, NEW.disposition_reason, NEW.disposed_by_user_id, NEW.disposed_at, NEW.source_entry_id, NEW.detail)
           IS DISTINCT FROM
           (OLD.status, OLD.disposition, OLD.disposition_reason, OLD.disposed_by_user_id, OLD.disposed_at, OLD.source_entry_id, OLD.detail) THEN
          RAISE EXCEPTION 'A resolved staff time reconciliation item keeps its decision and the detail it was decided on'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_history_reconciliation_items_identity ON timekeeping_history_reconciliation_items;
      CREATE TRIGGER timekeeping_history_reconciliation_items_identity
        BEFORE UPDATE OR DELETE ON timekeeping_history_reconciliation_items
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_history_item_identity();

      DROP TRIGGER IF EXISTS timekeeping_history_reconciliation_items_no_truncate ON timekeeping_history_reconciliation_items;
      CREATE TRIGGER timekeeping_history_reconciliation_items_no_truncate
        BEFORE TRUNCATE ON timekeeping_history_reconciliation_items
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_history_item_identity();
    SQL
  end
end
