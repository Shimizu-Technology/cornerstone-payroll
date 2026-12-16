# frozen_string_literal: true

# Legal and retention holds on retained workforce evidence (p5.01, #897). A
# hold is placed with a reason and released with a reason; it is never deleted
# and nothing about it changes except its one release. Holds are evidence of
# their own, so a rollback refuses to drop a table that holds any. An active
# hold's only allowed write is its complete release (when, by whom, why).
module ExternalWorkforceEvidenceHoldGuards
  TABLE = "external_workforce_evidence_holds"
  TABLES = [ TABLE ].freeze
  FUNCTIONS = %w[protect_external_workforce_evidence_holds].freeze

  # Runs before any destructive step of a rollback. Expects the caller's
  # lock_timeout and row_security = off.
  def self.refuse_retained_evidence!(connection, tables = TABLES)
    present = tables.select { |table| connection.table_exists?(table) }
    return if present.empty?

    connection.execute("LOCK TABLE #{present.join(', ')} IN ACCESS EXCLUSIVE MODE")
    retained = present.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
    return unless retained

    raise ActiveRecord::IrreversibleMigration,
      "Workforce evidence holds must be retained. Roll back application code instead."
  end

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_external_workforce_evidence_holds() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Workforce evidence holds are retained and cannot be deleted; release the hold instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.released_at IS NOT NULL THEN
          RAISE EXCEPTION 'A released workforce evidence hold cannot change'
            USING ERRCODE = 'check_violation';
        END IF;

        -- An active hold changes once, and only by its complete, reasoned
        -- release: no other write (not even updated_at alone) is allowed.
        IF NEW.released_at IS NULL OR NEW.released_by_user_id IS NULL
           OR length(btrim(coalesce(NEW.release_reason, ''))) < 10 THEN
          RAISE EXCEPTION 'An active workforce evidence hold can only be released, with who released it and why'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.source_system, NEW.scope_kind, NEW.snapshot_id, NEW.employee_id, NEW.covers_from,
            NEW.covers_through, NEW.reason, NEW.placed_by_user_id, NEW.placed_at, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.source_system, OLD.scope_kind, OLD.snapshot_id, OLD.employee_id, OLD.covers_from,
            OLD.covers_through, OLD.reason, OLD.placed_by_user_id, OLD.placed_at, OLD.created_at) THEN
          RAISE EXCEPTION 'A workforce evidence hold''s scope and reason are immutable; only its release is recorded'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS external_workforce_evidence_holds_release_only ON external_workforce_evidence_holds;
      CREATE TRIGGER external_workforce_evidence_holds_release_only
        BEFORE UPDATE OR DELETE ON external_workforce_evidence_holds
        FOR EACH ROW EXECUTE FUNCTION protect_external_workforce_evidence_holds();

      DROP TRIGGER IF EXISTS external_workforce_evidence_holds_no_truncate ON external_workforce_evidence_holds;
      CREATE TRIGGER external_workforce_evidence_holds_no_truncate
        BEFORE TRUNCATE ON external_workforce_evidence_holds
        FOR EACH STATEMENT EXECUTE FUNCTION protect_external_workforce_evidence_holds();
    SQL
  end
end
