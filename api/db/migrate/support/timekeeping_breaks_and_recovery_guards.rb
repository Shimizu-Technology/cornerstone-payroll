# frozen_string_literal: true

module TimekeepingBreaksAndRecoveryGuards
  # The breaks migration installs the guards without kiosk columns, which
  # arrive in 20261207120000 (p1.08 B3, spec 8.1 M4); the integrity snapshot
  # includes them. With kiosk columns a break's kiosk ids are frozen, and its
  # end channel is written once, on the active -> completed update.
  def self.schema_sql(include_kiosk: false, include_worker_undo: false, include_meal_minimum: false)
    kiosk_identity_new = include_kiosk ? ",\n              NEW.kiosk_device_id, NEW.kiosk_session_id" : ""
    kiosk_identity_old = include_kiosk ? ",\n              OLD.kiosk_device_id, OLD.kiosk_session_id" : ""
    if include_meal_minimum
      kiosk_identity_new += ", NEW.minimum_unpaid_meal_seconds"
      kiosk_identity_old += ", OLD.minimum_unpaid_meal_seconds"
    end
    end_channel_guard = if include_kiosk
      undo_clear_clause = if include_worker_undo
        "             OR (OLD.status = 'completed' AND NEW.status = 'active' AND OLD.undo_reopened_at IS NULL AND NEW.undo_reopened_at IS NOT NULL AND NEW.end_capture_channel IS NULL)\n"
      else
        ""
      end
      <<-SQL
          IF NEW.end_capture_channel IS DISTINCT FROM OLD.end_capture_channel
             AND NOT (
               (OLD.end_capture_channel IS NULL AND OLD.status = 'active' AND NEW.status = 'completed')
#{undo_clear_clause}             ) THEN
            RAISE EXCEPTION 'Timekeeping break end capture channel can only be set once, when the break ends'
              USING ERRCODE = 'check_violation';
          END IF;

      SQL
    else
      ""
    end

    shift_undone_break_check = if include_worker_undo
      <<-SQL

        IF NEW.status = 'undone' THEN
          IF EXISTS (
            SELECT 1
            FROM timekeeping_breaks
            WHERE company_id = NEW.company_id
              AND shift_id = NEW.id
              AND status <> 'undone'
          ) THEN
            RAISE EXCEPTION 'Cannot undo shift while a non-undone break exists'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;
      SQL
    else
      ""
    end

    completed_shift_break_filter = include_worker_undo ? "\n              AND status <> 'undone'" : ""

    break_lifecycle_status_guards = if include_worker_undo
      <<-SQL
          IF OLD.status = 'undone' THEN
            RAISE EXCEPTION 'Undone timekeeping breaks are immutable'
              USING ERRCODE = 'check_violation';
          END IF;

          IF OLD.undo_reopened_at IS NOT NULL
             AND (NEW.undo_reopened_at, NEW.undo_reopened_action_key)
                 IS DISTINCT FROM (OLD.undo_reopened_at, OLD.undo_reopened_action_key) THEN
            RAISE EXCEPTION 'Timekeeping break undo reopen metadata is written once'
              USING ERRCODE = 'check_violation';
          END IF;

          IF OLD.status = 'completed' THEN
            IF NOT (
              NEW.status = 'active'
              AND OLD.undo_reopened_at IS NULL
              AND NEW.undo_reopened_at IS NOT NULL
              AND NEW.undo_reopened_action_key IS NOT NULL
              AND NEW.undo_reopened_at >= OLD.ended_at
              AND NEW.undo_reopened_at <= OLD.ended_at + INTERVAL '30 seconds'
              AND NEW.ended_at IS NULL
              AND NEW.end_work_date IS NULL
              AND NEW.duration_seconds IS NULL
              AND NEW.end_action_key IS NULL
              AND NEW.undone_at IS NULL
              AND NEW.undone_action_key IS NULL
            ) THEN
              RAISE EXCEPTION 'Completed timekeeping breaks are immutable'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;

          IF OLD.status = 'active' THEN
            IF NEW.status = 'undone' THEN
              IF NEW.undone_at IS NULL
                 OR NEW.undone_at < OLD.started_at
                 OR NEW.undone_at > OLD.started_at + INTERVAL '30 seconds' THEN
                RAISE EXCEPTION 'Active timekeeping breaks can only be undone within 30 seconds of start'
                  USING ERRCODE = 'check_violation';
              END IF;
            ELSIF NEW.status <> 'completed' THEN
              RAISE EXCEPTION 'Active timekeeping breaks can only transition to completed or undone'
                USING ERRCODE = 'check_violation';
            END IF;
          END IF;
      SQL
    else
      <<-SQL
          IF OLD.status = 'completed' THEN
            RAISE EXCEPTION 'Completed timekeeping breaks are immutable'
              USING ERRCODE = 'check_violation';
          END IF;

          IF OLD.status = 'active' AND NEW.status <> 'completed' THEN
            RAISE EXCEPTION 'Active timekeeping breaks can only transition to completed'
              USING ERRCODE = 'check_violation';
          END IF;
      SQL
    end

    completed_shift_allowed_break = include_worker_undo ? "NOT IN ('completed', 'undone')" : "<> 'completed'"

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

      CREATE OR REPLACE FUNCTION validate_timekeeping_shift_break_invariants() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.status IN ('working', 'completed') THEN
          IF EXISTS (
            SELECT 1
            FROM timekeeping_breaks
            WHERE company_id = NEW.company_id
              AND shift_id = NEW.id
              AND status = 'active'
          ) THEN
            RAISE EXCEPTION 'Cannot transition shift to % while a break is still active', NEW.status
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;
#{shift_undone_break_check}
        IF NEW.status = 'completed' THEN
          IF EXISTS (
            SELECT 1
            FROM timekeeping_breaks
            WHERE company_id = NEW.company_id
              AND shift_id = NEW.id#{completed_shift_break_filter}
              AND (
                started_at < NEW.clocked_in_at
                OR ended_at IS NULL
                OR ended_at > NEW.clocked_out_at
              )
          ) THEN
            RAISE EXCEPTION 'All timekeeping breaks must fall within the completed shift interval'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shifts_break_invariants ON timekeeping_shifts;
      CREATE TRIGGER timekeeping_shifts_break_invariants
        BEFORE UPDATE ON timekeeping_shifts
        FOR EACH ROW EXECUTE FUNCTION validate_timekeeping_shift_break_invariants();

      CREATE OR REPLACE FUNCTION protect_timekeeping_break_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        shift_status text;
        shift_in timestamp;
        shift_out timestamp;
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping breaks are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF TG_OP = 'UPDATE' THEN
          IF (NEW.id, NEW.company_id, NEW.clock_subject_id, NEW.employee_id, NEW.shift_id,
              NEW.module_switch_id, NEW.actor_user_id, NEW.employee_account_link_id,
              NEW.break_type, NEW.capture_channel, NEW.started_at, NEW.start_work_date,
              NEW.workweek_started_on, NEW.timezone, NEW.notes, NEW.start_action_key,
              NEW.metadata, NEW.created_at#{kiosk_identity_new})
             IS DISTINCT FROM
             (OLD.id, OLD.company_id, OLD.clock_subject_id, OLD.employee_id, OLD.shift_id,
              OLD.module_switch_id, OLD.actor_user_id, OLD.employee_account_link_id,
              OLD.break_type, OLD.capture_channel, OLD.started_at, OLD.start_work_date,
              OLD.workweek_started_on, OLD.timezone, OLD.notes, OLD.start_action_key,
              OLD.metadata, OLD.created_at#{kiosk_identity_old}) THEN
            RAISE EXCEPTION 'Timekeeping break start facts, notes, and metadata are immutable'
              USING ERRCODE = 'check_violation';
          END IF;

#{end_channel_guard}#{break_lifecycle_status_guards}        END IF;

        SELECT status, clocked_in_at, clocked_out_at
          INTO shift_status, shift_in, shift_out
          FROM timekeeping_shifts
         WHERE id = NEW.shift_id
           AND company_id = NEW.company_id
           AND clock_subject_id = NEW.clock_subject_id
           FOR SHARE;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'Timekeeping break shift was not found in the same tenant and clock subject'
            USING ERRCODE = 'foreign_key_violation';
        END IF;

        IF NEW.started_at < shift_in THEN
          RAISE EXCEPTION 'Timekeeping break cannot start before its shift'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.status = 'active' AND shift_status <> 'on_break' THEN
          RAISE EXCEPTION 'Active timekeeping break requires shift status on_break'
            USING ERRCODE = 'check_violation';
        END IF;

        IF shift_status = 'completed' THEN
          IF NEW.status #{completed_shift_allowed_break} THEN
            RAISE EXCEPTION 'Completed shift cannot contain an active break'
              USING ERRCODE = 'check_violation';
          END IF;

          IF NEW.ended_at > shift_out THEN
            RAISE EXCEPTION 'Timekeeping break cannot end after its shift'
              USING ERRCODE = 'check_violation';
          END IF;
        ELSIF NEW.ended_at IS NOT NULL AND shift_out IS NOT NULL AND NEW.ended_at > shift_out THEN
          RAISE EXCEPTION 'Timekeeping break cannot end after its shift'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_breaks_lifecycle ON timekeeping_breaks;
      CREATE TRIGGER timekeeping_breaks_lifecycle
        BEFORE INSERT OR UPDATE OR DELETE ON timekeeping_breaks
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
