# frozen_string_literal: true

module TimekeepingBreaksAndRecoveryGuards
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_shift_entry_source() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.entry_source IS DISTINCT FROM OLD.entry_source THEN
          RAISE EXCEPTION 'Timekeeping shift entry source is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shifts_entry_source_immutable ON timekeeping_shifts;
      CREATE TRIGGER timekeeping_shifts_entry_source_immutable
        BEFORE UPDATE ON timekeeping_shifts
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_shift_entry_source();

      CREATE OR REPLACE FUNCTION protect_timekeeping_break_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping breaks are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.clock_subject_id, NEW.employee_id, NEW.shift_id,
            NEW.module_switch_id, NEW.actor_user_id, NEW.employee_account_link_id,
            NEW.break_type, NEW.capture_channel, NEW.started_at, NEW.start_work_date,
            NEW.workweek_started_on, NEW.timezone, NEW.start_action_key, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.clock_subject_id, OLD.employee_id, OLD.shift_id,
            OLD.module_switch_id, OLD.actor_user_id, OLD.employee_account_link_id,
            OLD.break_type, OLD.capture_channel, OLD.started_at, OLD.start_work_date,
            OLD.workweek_started_on, OLD.timezone, OLD.start_action_key, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping break start facts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'completed' THEN
          RAISE EXCEPTION 'Completed timekeeping breaks are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_breaks_lifecycle ON timekeeping_breaks;
      CREATE TRIGGER timekeeping_breaks_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_breaks
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_break_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_breaks_no_truncate ON timekeeping_breaks;
      CREATE TRIGGER timekeeping_breaks_no_truncate
        BEFORE TRUNCATE ON timekeeping_breaks
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_break_lifecycle();

      CREATE OR REPLACE FUNCTION prevent_timekeeping_recovery_evidence_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Timekeeping exception and recovery evidence is append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shift_exceptions_append_only ON timekeeping_shift_exceptions;
      CREATE TRIGGER timekeeping_shift_exceptions_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_shift_exceptions
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_recovery_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_shift_exceptions_no_truncate ON timekeeping_shift_exceptions;
      CREATE TRIGGER timekeeping_shift_exceptions_no_truncate
        BEFORE TRUNCATE ON timekeeping_shift_exceptions
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_recovery_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_recovery_events_append_only ON timekeeping_recovery_events;
      CREATE TRIGGER timekeeping_recovery_events_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_recovery_events
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_recovery_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_recovery_events_no_truncate ON timekeeping_recovery_events;
      CREATE TRIGGER timekeeping_recovery_events_no_truncate
        BEFORE TRUNCATE ON timekeeping_recovery_events
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_recovery_evidence_mutation();
    SQL
  end
end
