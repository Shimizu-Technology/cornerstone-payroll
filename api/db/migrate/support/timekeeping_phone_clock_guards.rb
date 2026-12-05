# frozen_string_literal: true

module TimekeepingPhoneClockGuards
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_clock_subject_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping clock subjects are retained for history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.subject_kind, NEW.employee_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.subject_kind, OLD.employee_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping clock subject identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_clock_subjects_lifecycle ON timekeeping_clock_subjects;
      CREATE TRIGGER timekeeping_clock_subjects_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_clock_subjects
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_clock_subject_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_clock_subjects_no_truncate ON timekeeping_clock_subjects;
      CREATE TRIGGER timekeeping_clock_subjects_no_truncate
        BEFORE TRUNCATE ON timekeeping_clock_subjects
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_clock_subject_lifecycle();

      CREATE OR REPLACE FUNCTION protect_timekeeping_shift_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping shifts are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.clock_subject_id, NEW.module_switch_id, NEW.timezone,
            NEW.clocked_in_at, NEW.clock_in_work_date, NEW.workweek_started_on, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.clock_subject_id, OLD.module_switch_id, OLD.timezone,
            OLD.clocked_in_at, OLD.clock_in_work_date, OLD.workweek_started_on, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping shift start facts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'completed' THEN
          RAISE EXCEPTION 'Completed timekeeping shifts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shifts_lifecycle ON timekeeping_shifts;
      CREATE TRIGGER timekeeping_shifts_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_shifts
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_shift_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_shifts_no_truncate ON timekeeping_shifts;
      CREATE TRIGGER timekeeping_shifts_no_truncate
        BEFORE TRUNCATE ON timekeeping_shifts
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_shift_lifecycle();

      CREATE OR REPLACE FUNCTION prevent_timekeeping_evidence_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Timekeeping punch and action evidence is append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_punches_append_only ON timekeeping_punches;
      CREATE TRIGGER timekeeping_punches_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_punches
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_punches_no_truncate ON timekeeping_punches;
      CREATE TRIGGER timekeeping_punches_no_truncate
        BEFORE TRUNCATE ON timekeeping_punches
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_clock_actions_append_only ON timekeeping_clock_actions;
      CREATE TRIGGER timekeeping_clock_actions_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_clock_actions
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_clock_actions_no_truncate ON timekeeping_clock_actions;
      CREATE TRIGGER timekeeping_clock_actions_no_truncate
        BEFORE TRUNCATE ON timekeeping_clock_actions
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_evidence_mutation();
    SQL
  end
end
