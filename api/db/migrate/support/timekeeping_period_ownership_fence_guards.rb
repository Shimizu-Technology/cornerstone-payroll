# frozen_string_literal: true

# Dated period ownership fence (p3.16, #889). One fence row per company says
# which writer owns each pay period: periods ending before native_effective_on
# stay with the legacy external time source, periods starting on or after it
# belong to native Payroll timekeeping. The row is a two-phase state machine
# so an interrupted activation, even one that saw no native punches, is
# recorded and keeps both writers closed:
#
#   legacy_only -> activating_native -> native_active
#   activating_native / native_active -> rolling_back_to_legacy -> legacy_only
#
# The database enforces the machine, not only application code:
# - activation_generation never decreases, and rises by exactly one on every
#   begin_activation / begin_rollback, so a stale retry cannot reopen a writer;
# - native_effective_on only changes while the fence is legacy_only;
# - native_active requires the verified external fence and in-flight proof;
# - fence rows and events are retained evidence (no DELETE/TRUNCATE) and the
#   event history is append-only.
module TimekeepingPeriodOwnershipFenceGuards
  FENCE_TABLE = "timekeeping_period_ownership_fences"
  EVENT_TABLE = "timekeeping_period_ownership_fence_events"
  TABLES = [ EVENT_TABLE, FENCE_TABLE ].freeze

  # Runs before any destructive step of a rollback, so a database holding
  # fence evidence keeps its schema and only application code rolls back.
  # Expects the caller's lock_timeout and row_security = off settings.
  def self.refuse_retained_evidence!(connection, tables = TABLES)
    present = tables.select { |table| connection.table_exists?(table) }
    return if present.empty?

    connection.execute("LOCK TABLE #{present.join(', ')} IN ACCESS EXCLUSIVE MODE")
    retained = present.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
    return unless retained

    raise ActiveRecord::IrreversibleMigration,
      "Period ownership fence evidence must be retained. Roll back application code instead."
  end

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_period_ownership_fences() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Period ownership fences are retained evidence and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.created_at) IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Period ownership fence identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.activation_generation < OLD.activation_generation THEN
          RAISE EXCEPTION 'Period ownership fence generation cannot move backward'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NOT (
          (OLD.state = 'legacy_only' AND NEW.state IN ('legacy_only', 'activating_native')) OR
          (OLD.state = 'activating_native' AND NEW.state IN ('activating_native', 'native_active', 'rolling_back_to_legacy')) OR
          (OLD.state = 'native_active' AND NEW.state IN ('native_active', 'rolling_back_to_legacy')) OR
          (OLD.state = 'rolling_back_to_legacy' AND NEW.state IN ('rolling_back_to_legacy', 'legacy_only'))
        ) THEN
          RAISE EXCEPTION 'Period ownership fence cannot move from % to %', OLD.state, NEW.state
            USING ERRCODE = 'check_violation';
        END IF;

        -- A begin step opens a new attempt: exactly one generation higher.
        -- Every other change stays inside the attempt it belongs to.
        IF NEW.state <> OLD.state AND NEW.state IN ('activating_native', 'rolling_back_to_legacy') THEN
          IF NEW.activation_generation <> OLD.activation_generation + 1 THEN
            RAISE EXCEPTION 'Beginning a period ownership attempt must raise the generation by one'
              USING ERRCODE = 'check_violation';
          END IF;
        ELSIF NEW.activation_generation <> OLD.activation_generation THEN
          RAISE EXCEPTION 'Only beginning an activation or rollback changes the fence generation'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.state <> 'legacy_only' AND NEW.native_effective_on IS DISTINCT FROM OLD.native_effective_on THEN
          RAISE EXCEPTION 'The native effective date can change only while the fence is legacy_only'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_period_ownership_fences_lifecycle ON timekeeping_period_ownership_fences;
      CREATE TRIGGER timekeeping_period_ownership_fences_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_period_ownership_fences
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_period_ownership_fences();

      DROP TRIGGER IF EXISTS timekeeping_period_ownership_fences_no_truncate ON timekeeping_period_ownership_fences;
      CREATE TRIGGER timekeeping_period_ownership_fences_no_truncate
        BEFORE TRUNCATE ON timekeeping_period_ownership_fences
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_period_ownership_fences();

      CREATE OR REPLACE FUNCTION protect_timekeeping_period_ownership_fence_events() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Period ownership fence events are append-only evidence'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_period_ownership_fence_events_append_only ON timekeeping_period_ownership_fence_events;
      CREATE TRIGGER timekeeping_period_ownership_fence_events_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_period_ownership_fence_events
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_period_ownership_fence_events();

      DROP TRIGGER IF EXISTS timekeeping_period_ownership_fence_events_no_truncate ON timekeeping_period_ownership_fence_events;
      CREATE TRIGGER timekeeping_period_ownership_fence_events_no_truncate
        BEFORE TRUNCATE ON timekeeping_period_ownership_fence_events
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_period_ownership_fence_events();
    SQL
  end
end
