# frozen_string_literal: true

# Retention guards for timekeeping period locks and the system record of an
# overdue shift's automatic close (p2.09). Installed by the migration and
# re-installed on every schema load through DatabaseIntegrity.snapshot_sql.
module TimekeepingPeriodLockGuards
  TABLES = %w[
    timekeeping_period_locks
    timekeeping_shift_auto_closures
  ].freeze

  # with_actor_kinds also keeps the recorded locked_by_kind (who made the
  # lock: the firm or the client's team) as an immutable fact. The current
  # schema (DatabaseIntegrity) passes true; migrations from before that
  # column existed use the default.
  def self.schema_sql(with_actor_kinds: false)
    new_kind = with_actor_kinds ? ", NEW.locked_by_kind" : ""
    old_kind = with_actor_kinds ? ", OLD.locked_by_kind" : ""
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_period_lock_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping period locks are retained for audit history and cannot be deleted; unlock them instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.starts_on, NEW.ends_on, NEW.lock_reason, NEW.locked_by_user_id,
            NEW.locked_at, NEW.action_key, NEW.request_fingerprint, NEW.created_at#{new_kind})
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.starts_on, OLD.ends_on, OLD.lock_reason, OLD.locked_by_user_id,
            OLD.locked_at, OLD.action_key, OLD.request_fingerprint, OLD.created_at#{old_kind}) THEN
          RAISE EXCEPTION 'Timekeeping period lock facts are immutable; unlock it and lock a new period instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'unlocked' THEN
          RAISE EXCEPTION 'Unlocked timekeeping period locks are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_period_locks_lifecycle ON timekeeping_period_locks;
      CREATE TRIGGER timekeeping_period_locks_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_period_locks
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_period_lock_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_period_locks_no_truncate ON timekeeping_period_locks;
      CREATE TRIGGER timekeeping_period_locks_no_truncate
        BEFORE TRUNCATE ON timekeeping_period_locks
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_period_lock_lifecycle();

      CREATE OR REPLACE FUNCTION prevent_timekeeping_shift_auto_closure_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Automatic shift close records are append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shift_auto_closures_append_only ON timekeeping_shift_auto_closures;
      CREATE TRIGGER timekeeping_shift_auto_closures_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_shift_auto_closures
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_shift_auto_closure_mutation();

      DROP TRIGGER IF EXISTS timekeeping_shift_auto_closures_no_truncate ON timekeeping_shift_auto_closures;
      CREATE TRIGGER timekeeping_shift_auto_closures_no_truncate
        BEFORE TRUNCATE ON timekeeping_shift_auto_closures
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_shift_auto_closure_mutation();

      CREATE OR REPLACE FUNCTION guard_timekeeping_shift_auto_closure_insert() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        shift_status text;
        shift_in timestamp;
        shift_out timestamp;
      BEGIN
        SELECT status, clocked_in_at, clocked_out_at INTO shift_status, shift_in, shift_out
          FROM timekeeping_shifts
         WHERE id = NEW.shift_id
           AND company_id = NEW.company_id
           AND clock_subject_id = NEW.clock_subject_id
         FOR SHARE;

        IF shift_status IS DISTINCT FROM 'completed'
           OR shift_in IS DISTINCT FROM NEW.original_clocked_in_at
           OR shift_out IS DISTINCT FROM NEW.closed_at THEN
          RAISE EXCEPTION 'An automatic close record must match the completed shift it closed'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shift_auto_closures_insert_guard ON timekeeping_shift_auto_closures;
      CREATE TRIGGER timekeeping_shift_auto_closures_insert_guard
        BEFORE INSERT ON timekeeping_shift_auto_closures
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_shift_auto_closure_insert();
    SQL
  end
end
