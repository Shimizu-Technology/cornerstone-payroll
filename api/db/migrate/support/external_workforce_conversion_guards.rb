# frozen_string_literal: true

# External workforce history conversion (p3.13, #886). Conversion rows are the
# provenance between a stored p3.12 snapshot record (original evidence, never
# touched) and the native Payroll record it became, or the reason it did not.
# Runs and items are retained: nothing is deleted, an item that has converted
# keeps its source and target forever, and identity never changes.
module ExternalWorkforceConversionGuards
  TABLES = %w[external_workforce_conversion_links external_workforce_conversion_items external_workforce_conversion_runs].freeze
  FUNCTIONS = %w[protect_external_workforce_conversion_runs protect_external_workforce_conversion_items
                 protect_external_workforce_conversion_links].freeze

  # Runs before any destructive step of a rollback: a database that holds
  # conversion provenance keeps its schema. Expects the caller's lock_timeout
  # and row_security settings, so even a forced-RLS table with no company scope
  # is counted.
  def self.refuse_retained_provenance!(connection, tables = TABLES)
    present = tables.select { |table| connection.table_exists?(table) }
    return if present.empty?

    connection.execute("LOCK TABLE #{present.join(', ')} IN ACCESS EXCLUSIVE MODE")
    retained = present.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
    return unless retained

    raise ActiveRecord::IrreversibleMigration,
      "External workforce conversion provenance must be retained. Roll back application code instead."
  end

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_external_workforce_conversion_runs() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'External workforce conversion runs are retained provenance and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_system, NEW.snapshot_id, NEW.started_by_user_id, NEW.started_at, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_system, OLD.snapshot_id, OLD.started_by_user_id, OLD.started_at, OLD.created_at) THEN
          RAISE EXCEPTION 'External workforce conversion run identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'superseded' AND NEW.status <> 'superseded' THEN
          RAISE EXCEPTION 'A superseded conversion run cannot resume; a newer snapshot has been converted'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_conversion_runs_lifecycle ON external_workforce_conversion_runs;
      CREATE TRIGGER external_workforce_conversion_runs_lifecycle
        BEFORE UPDATE OR DELETE ON external_workforce_conversion_runs
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_conversion_runs();

      DROP TRIGGER IF EXISTS external_workforce_conversion_runs_no_truncate ON external_workforce_conversion_runs;
      CREATE TRIGGER external_workforce_conversion_runs_no_truncate
        BEFORE TRUNCATE ON external_workforce_conversion_runs
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_conversion_runs();

      CREATE OR REPLACE FUNCTION protect_external_workforce_conversion_items() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'External workforce conversion items are retained provenance and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_system, NEW.run_id, NEW.snapshot_id, NEW.source_record_id,
            NEW.record_type, NEW.source_id, NEW.payload_sha256, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_system, OLD.run_id, OLD.snapshot_id, OLD.source_record_id,
            OLD.record_type, OLD.source_id, OLD.payload_sha256, OLD.created_at) THEN
          RAISE EXCEPTION 'External workforce conversion item source identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.disposition IN ('converted', 'skipped_existing') AND
           (NEW.disposition, NEW.target_type, NEW.target_id) IS DISTINCT FROM (OLD.disposition, OLD.target_type, OLD.target_id) THEN
          RAISE EXCEPTION 'A converted external workforce record keeps its native target'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_conversion_items_lifecycle ON external_workforce_conversion_items;
      CREATE TRIGGER external_workforce_conversion_items_lifecycle
        BEFORE UPDATE OR DELETE ON external_workforce_conversion_items
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_conversion_items();

      DROP TRIGGER IF EXISTS external_workforce_conversion_items_no_truncate ON external_workforce_conversion_items;
      CREATE TRIGGER external_workforce_conversion_items_no_truncate
        BEFORE TRUNCATE ON external_workforce_conversion_items
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_conversion_items();

      CREATE OR REPLACE FUNCTION protect_external_workforce_conversion_links() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'External workforce conversion links are append-only provenance'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_conversion_links_append_only ON external_workforce_conversion_links;
      CREATE TRIGGER external_workforce_conversion_links_append_only
        BEFORE UPDATE OR DELETE ON external_workforce_conversion_links
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_conversion_links();

      DROP TRIGGER IF EXISTS external_workforce_conversion_links_no_truncate ON external_workforce_conversion_links;
      CREATE TRIGGER external_workforce_conversion_links_no_truncate
        BEFORE TRUNCATE ON external_workforce_conversion_links
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_conversion_links();
    SQL
  end
end
