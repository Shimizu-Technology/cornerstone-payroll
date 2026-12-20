# frozen_string_literal: true

module TimekeepingPhoneClockGuards
  # With worker undo (20261209153000), a worker at the kiosk may undo a
  # just-saved punch within 30 seconds of its timestamp (the service enforces a
  # 15-second window; the trigger uses only row timestamps, never wall-clock
  # now(), so travel_to specs stay deterministic):
  # - an active working shift may transition to 'undone' within 30s of clocked_in_at;
  # - a completed shift may reopen once (OLD.undo_reopened_at IS NULL) within
  #   30s of OLD.clocked_out_at;
  # - a punch may be stamped undone_at / undone_action_key once within 30s of
  #   occurred_at, while timekeeping_clock_actions remains strictly append-only.
  #
  # With worker withdrawal (20261218200000, AP-6), a worker's own pending
  # manual entry may move once from 'completed' to 'withdrawn': only status
  # and withdrawn_at change (updated_at aside), so its recorded times stay
  # exactly as entered, and a withdrawn shift is immutable.
  def self.schema_sql(include_worker_undo: false, include_withdrawal: false)
    withdrawal_guards = if include_withdrawal
      <<~SQL.gsub(/^(?=.)/, "        ")
        IF OLD.status = 'withdrawn' THEN
          RAISE EXCEPTION 'Withdrawn timekeeping shifts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.status = 'withdrawn' THEN
          IF OLD.status = 'completed'
             AND OLD.entry_source = 'manual_recovery'
             AND OLD.withdrawn_at IS NULL
             AND NEW.withdrawn_at IS NOT NULL
             AND NEW.withdrawn_at >= OLD.clocked_out_at
             AND (to_jsonb(NEW) - ARRAY['status', 'withdrawn_at', 'updated_at'])
                 = (to_jsonb(OLD) - ARRAY['status', 'withdrawn_at', 'updated_at']) THEN
            RETURN NEW;
          END IF;
          RAISE EXCEPTION 'Only a completed manual entry can be withdrawn, and nothing else about it can change'
            USING ERRCODE = 'check_violation';
        END IF;

      SQL
    else
      ""
    end

    shift_undo_guards = if include_worker_undo
      <<~SQL.gsub(/^(?=.)/, "        ")
        IF OLD.status = 'undone' THEN
          RAISE EXCEPTION 'Undone timekeeping shifts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.undo_reopened_at IS NOT NULL
           AND (NEW.undo_reopened_at, NEW.undo_reopened_action_key)
               IS DISTINCT FROM (OLD.undo_reopened_at, OLD.undo_reopened_action_key) THEN
          RAISE EXCEPTION 'Timekeeping shift undo reopen metadata is written once'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.status = 'undone' THEN
          IF OLD.status <> 'working'
             OR NEW.undone_at IS NULL
             OR NEW.undone_at < OLD.clocked_in_at
             OR NEW.undone_at > OLD.clocked_in_at + INTERVAL '30 seconds' THEN
            RAISE EXCEPTION 'Timekeeping shifts can only be undone from working within 30 seconds of clock-in'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        IF OLD.status = 'completed' THEN
          IF NEW.status IN ('working', 'on_break')
             AND OLD.undo_reopened_at IS NULL
             AND NEW.undo_reopened_at IS NOT NULL
             AND NEW.undo_reopened_action_key IS NOT NULL
             AND NEW.undo_reopened_at >= OLD.clocked_out_at
             AND NEW.undo_reopened_at <= OLD.clocked_out_at + INTERVAL '30 seconds'
             AND NEW.clocked_out_at IS NULL
             AND NEW.clock_out_work_date IS NULL
             AND NEW.worked_seconds IS NULL
             AND NEW.undone_at IS NULL
             AND NEW.undone_action_key IS NULL THEN
            RETURN NEW;
          END IF;
          RAISE EXCEPTION 'Completed timekeeping shifts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;
      SQL
    else
      <<~SQL.gsub(/^(?=.)/, "        ")
        IF OLD.status = 'completed' THEN
          RAISE EXCEPTION 'Completed timekeeping shifts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;
      SQL
    end

    punch_undo_branch = if include_worker_undo
      <<~SQL.gsub(/^(?=.)/, "        ")
        IF TG_OP = 'UPDATE' AND TG_TABLE_NAME = 'timekeeping_punches' THEN
          IF OLD.undone_at IS NULL
             AND NEW.undone_at IS NOT NULL
             AND NEW.undone_action_key IS NOT NULL
             AND NEW.undone_at >= OLD.occurred_at
             AND NEW.undone_at <= OLD.occurred_at + INTERVAL '30 seconds'
             AND (to_jsonb(NEW) - ARRAY['undone_at', 'undone_action_key'])
                 = (to_jsonb(OLD) - ARRAY['undone_at', 'undone_action_key']) THEN
            RETURN NEW;
          END IF;
        END IF;

      SQL
    else
      ""
    end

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

#{withdrawal_guards}#{shift_undo_guards}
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
#{punch_undo_branch}        RAISE EXCEPTION 'Timekeeping punch and action evidence is append-only and cannot be modified or deleted'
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
