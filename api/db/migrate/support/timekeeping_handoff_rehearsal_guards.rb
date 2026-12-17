# frozen_string_literal: true

# Scheduled clock handoff rehearsal and readiness gate evidence (p3.17, #890).
#
# - timekeeping_handoff_rehearsals: immutable append-only records of every
#   readiness evaluation, rehearsal dry run, and end-to-end rehearsal drill.
#   Database triggers enforce:
#   - demo-company-only inserts during Phase 3,
#   - disburses_money = false (CHECK constraint),
#   - clearance_digest present iff outcome = 'cleared' (CHECK constraint),
#   - append-only immutability (no UPDATE, DELETE, or TRUNCATE).
# - timekeeping_handoff_rehearsal_items: immutable append-only per-item verdicts
#   across all 6 release-blocking checks (unexplained_difference,
#   undelivered_payment, delayed_receipt, precreated_draft, published_calendar,
#   legacy_item_routed_forward) carrying owner, deadline, paying path proof,
#   and original evidence checksum.
module TimekeepingHandoffRehearsalGuards
  REHEARSAL_TABLE = "timekeeping_handoff_rehearsals"
  ITEM_TABLE = "timekeeping_handoff_rehearsal_items"
  TABLES = [ ITEM_TABLE, REHEARSAL_TABLE ].freeze

  # Runs before any destructive step of a rollback, so a database holding
  # rehearsal or gate clearance evidence keeps its schema and only application
  # code rolls back. Expects the caller's lock_timeout and row_security = off.
  def self.refuse_retained_evidence!(connection, tables = TABLES)
    present = tables.select { |table| connection.table_exists?(table) }
    return if present.empty?

    connection.execute("LOCK TABLE #{present.join(', ')} IN ACCESS EXCLUSIVE MODE")
    retained = present.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
    return unless retained

    raise ActiveRecord::IrreversibleMigration,
      "Clock handoff rehearsal evidence must be retained. Roll back application code instead."
  end

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION guard_timekeeping_handoff_rehearsal_demo_only() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM companies
          WHERE id = NEW.company_id
            AND demo = true
            AND payroll_environment = 'live'
            AND test_workspace_purpose IS NULL
            AND migration_source_company_id IS NULL
        ) THEN
          RAISE EXCEPTION 'Clock handoff rehearsals are available only for non-practice demo companies during Phase 3'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_handoff_rehearsals_demo_only ON timekeeping_handoff_rehearsals;
      CREATE TRIGGER timekeeping_handoff_rehearsals_demo_only
        BEFORE INSERT ON timekeeping_handoff_rehearsals
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_handoff_rehearsal_demo_only();

      CREATE OR REPLACE FUNCTION protect_timekeeping_handoff_rehearsals() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Clock handoff rehearsal records are append-only evidence'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_handoff_rehearsals_append_only ON timekeeping_handoff_rehearsals;
      CREATE TRIGGER timekeeping_handoff_rehearsals_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_handoff_rehearsals
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_handoff_rehearsals();

      DROP TRIGGER IF EXISTS timekeeping_handoff_rehearsals_no_truncate ON timekeeping_handoff_rehearsals;
      CREATE TRIGGER timekeeping_handoff_rehearsals_no_truncate
        BEFORE TRUNCATE ON timekeeping_handoff_rehearsals
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_handoff_rehearsals();

      CREATE OR REPLACE FUNCTION protect_timekeeping_handoff_rehearsal_items() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Clock handoff rehearsal items are append-only evidence'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_handoff_rehearsal_items_append_only ON timekeeping_handoff_rehearsal_items;
      CREATE TRIGGER timekeeping_handoff_rehearsal_items_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_handoff_rehearsal_items
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_handoff_rehearsal_items();

      DROP TRIGGER IF EXISTS timekeeping_handoff_rehearsal_items_no_truncate ON timekeeping_handoff_rehearsal_items;
      CREATE TRIGGER timekeeping_handoff_rehearsal_items_no_truncate
        BEFORE TRUNCATE ON timekeeping_handoff_rehearsal_items
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_handoff_rehearsal_items();
    SQL
  end
end
