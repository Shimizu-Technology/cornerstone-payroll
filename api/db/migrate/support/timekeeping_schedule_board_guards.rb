# frozen_string_literal: true

module TimekeepingScheduleBoardGuards
  def self.schema_sql
    <<~SQL
      DROP TRIGGER IF EXISTS timekeeping_schedule_presets_retention ON timekeeping_schedule_presets;
      CREATE TRIGGER timekeeping_schedule_presets_retention
        BEFORE UPDATE OR DELETE ON timekeeping_schedule_presets
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      DROP TRIGGER IF EXISTS timekeeping_schedule_presets_no_truncate ON timekeeping_schedule_presets;
      CREATE TRIGGER timekeeping_schedule_presets_no_truncate
        BEFORE TRUNCATE ON timekeeping_schedule_presets
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      CREATE OR REPLACE FUNCTION protect_timekeeping_scheduled_shift_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Scheduled shifts are retained for attendance history and cannot be deleted; clear them instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.clock_subject_id, NEW.employee_id, NEW.preset_id,
            NEW.work_date, NEW.timezone, NEW.starts_at, NEW.ends_at, NEW.early_clock_in_minutes,
            NEW.created_by_user_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.clock_subject_id, OLD.employee_id, OLD.preset_id,
            OLD.work_date, OLD.timezone, OLD.starts_at, OLD.ends_at, OLD.early_clock_in_minutes,
            OLD.created_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Scheduled shift facts are immutable; clear it and schedule a new shift instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'cleared' THEN
          RAISE EXCEPTION 'Cleared scheduled shifts are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        -- Recorded work is an attendance match, or any clock shift for the
        -- worker overlapping the scheduled window (worker recovery, kiosk).
        -- A shift still open covers at most 24 hours from its clock-in.
        IF NEW.status = 'cleared' AND (
          EXISTS (
            SELECT 1 FROM timekeeping_shift_attendances a
             WHERE a.scheduled_shift_id = NEW.id
               AND a.company_id = NEW.company_id
          ) OR EXISTS (
            SELECT 1 FROM timekeeping_shifts s
             WHERE s.company_id = NEW.company_id
               AND s.clock_subject_id = NEW.clock_subject_id
               AND s.clocked_in_at < NEW.ends_at
               AND COALESCE(s.clocked_out_at, s.clocked_in_at + interval '24 hours') > NEW.starts_at
          )
        ) THEN
          RAISE EXCEPTION 'A scheduled shift with recorded work cannot be cleared'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_scheduled_shifts_lifecycle ON timekeeping_scheduled_shifts;
      CREATE TRIGGER timekeeping_scheduled_shifts_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_scheduled_shifts
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_scheduled_shift_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_scheduled_shifts_no_truncate ON timekeeping_scheduled_shifts;
      CREATE TRIGGER timekeeping_scheduled_shifts_no_truncate
        BEFORE TRUNCATE ON timekeeping_scheduled_shifts
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_scheduled_shift_lifecycle();

      CREATE OR REPLACE FUNCTION prevent_timekeeping_shift_attendance_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Shift attendance evidence is append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shift_attendances_append_only ON timekeeping_shift_attendances;
      CREATE TRIGGER timekeeping_shift_attendances_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_shift_attendances
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_shift_attendance_mutation();

      DROP TRIGGER IF EXISTS timekeeping_shift_attendances_no_truncate ON timekeeping_shift_attendances;
      CREATE TRIGGER timekeeping_shift_attendances_no_truncate
        BEFORE TRUNCATE ON timekeeping_shift_attendances
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_shift_attendance_mutation();

      CREATE OR REPLACE FUNCTION guard_timekeeping_shift_attendance_insert() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        scheduled_status text;
      BEGIN
        IF NEW.scheduled_shift_id IS NULL THEN
          RETURN NEW;
        END IF;

        SELECT status INTO scheduled_status
          FROM timekeeping_scheduled_shifts
         WHERE id = NEW.scheduled_shift_id
           AND company_id = NEW.company_id
         FOR SHARE;

        IF scheduled_status IS NULL OR scheduled_status <> 'scheduled' THEN
          RAISE EXCEPTION 'Attendance can only match a scheduled shift that has not been cleared'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shift_attendances_scheduled_parent ON timekeeping_shift_attendances;
      CREATE TRIGGER timekeeping_shift_attendances_scheduled_parent
        BEFORE INSERT ON timekeeping_shift_attendances
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_shift_attendance_insert();

      CREATE OR REPLACE FUNCTION protect_timekeeping_assignment_flexible_hours() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.flexible_hours IS DISTINCT FROM OLD.flexible_hours THEN
          RAISE EXCEPTION 'Flexible hours is part of the assignment revision; create a new revision instead'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_worker_assignments_flexible_hours ON timekeeping_worker_assignments;
      CREATE TRIGGER timekeeping_worker_assignments_flexible_hours
        BEFORE UPDATE ON timekeeping_worker_assignments
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_assignment_flexible_hours();
    SQL
  end
end
