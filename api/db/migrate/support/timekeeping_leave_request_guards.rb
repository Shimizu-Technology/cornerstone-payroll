# frozen_string_literal: true

# p3.05 (#878): worker leave requests, their append-only decision history, and
# the rule that an approved leave request and a scheduled shift for the same
# worker never overlap. Both sides take the same per-worker transaction
# advisory lock before checking the other table, so two concurrent writers
# (one approving leave, one scheduling a shift) serialize and the second sees
# the first's committed row. No leave or PTO balance is read or written.
module TimekeepingLeaveRequestGuards
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION guard_timekeeping_leave_request_write() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Leave requests are retained with their decision history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF TG_OP = 'INSERT' THEN
          IF NEW.status <> 'pending' OR NEW.version <> 0 THEN
            RAISE EXCEPTION 'A leave request starts as pending at version 0'
              USING ERRCODE = 'check_violation';
          END IF;
        ELSE
          IF (NEW.id, NEW.company_id, NEW.clock_subject_id, NEW.employee_id, NEW.requested_by_user_id,
              NEW.leave_type, NEW.other_description, NEW.note, NEW.start_date, NEW.end_date, NEW.partial_day,
              NEW.start_time_minutes, NEW.end_time_minutes, NEW.timezone, NEW.starts_at, NEW.ends_at, NEW.created_at)
             IS DISTINCT FROM
             (OLD.id, OLD.company_id, OLD.clock_subject_id, OLD.employee_id, OLD.requested_by_user_id,
              OLD.leave_type, OLD.other_description, OLD.note, OLD.start_date, OLD.end_date, OLD.partial_day,
              OLD.start_time_minutes, OLD.end_time_minutes, OLD.timezone, OLD.starts_at, OLD.ends_at, OLD.created_at) THEN
            RAISE EXCEPTION 'Leave request facts are immutable; cancel it and request again instead'
              USING ERRCODE = 'check_violation';
          END IF;

          IF NEW.version <> OLD.version + 1 THEN
            RAISE EXCEPTION 'Every leave request change advances its version by one'
              USING ERRCODE = 'check_violation';
          END IF;

          IF NOT (
            (OLD.status = 'pending' AND NEW.status IN ('approved', 'declined', 'cancelled'))
            OR (OLD.status = 'cancelled' AND NEW.status = 'pending')
            OR (OLD.status IN ('approved', 'declined') AND NEW.status IN ('approved', 'declined', 'pending')
                AND NEW.status <> OLD.status)
          ) THEN
            RAISE EXCEPTION 'Leave request status cannot change from % to %', OLD.status, NEW.status
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        IF NEW.status = 'approved' THEN
          PERFORM pg_advisory_xact_lock(hashtextextended(
            'timekeeping_leave_schedule:' || NEW.company_id::text || ':' || NEW.clock_subject_id::text, 0));
          IF EXISTS (
            SELECT 1 FROM timekeeping_scheduled_shifts s
             WHERE s.company_id = NEW.company_id
               AND s.clock_subject_id = NEW.clock_subject_id
               AND s.status = 'scheduled'
               AND s.starts_at < NEW.ends_at
               AND s.ends_at > NEW.starts_at
          ) THEN
            RAISE EXCEPTION 'Approved leave conflicts with a scheduled shift for this worker; clear the shift first'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_leave_requests_guard ON timekeeping_leave_requests;
      CREATE TRIGGER timekeeping_leave_requests_guard
        BEFORE INSERT OR UPDATE OR DELETE ON timekeeping_leave_requests
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_leave_request_write();

      DROP TRIGGER IF EXISTS timekeeping_leave_requests_no_truncate ON timekeeping_leave_requests;
      CREATE TRIGGER timekeeping_leave_requests_no_truncate
        BEFORE TRUNCATE ON timekeeping_leave_requests
        FOR EACH STATEMENT EXECUTE FUNCTION guard_timekeeping_leave_request_write();

      CREATE OR REPLACE FUNCTION enforce_timekeeping_leave_request_history() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM timekeeping_leave_request_events e
           WHERE e.leave_request_id = NEW.id
             AND e.company_id = NEW.company_id
             AND e.version = NEW.version
             AND e.to_status = NEW.status
        ) THEN
          RAISE EXCEPTION 'Every leave request change needs its history event'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NULL;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_leave_requests_history ON timekeeping_leave_requests;
      CREATE CONSTRAINT TRIGGER timekeeping_leave_requests_history
        AFTER INSERT OR UPDATE ON timekeeping_leave_requests
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW EXECUTE FUNCTION enforce_timekeeping_leave_request_history();

      CREATE OR REPLACE FUNCTION guard_timekeeping_leave_request_event_insert() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        request_row timekeeping_leave_requests%ROWTYPE;
        previous_status text;
      BEGIN
        SELECT * INTO request_row
          FROM timekeeping_leave_requests
         WHERE id = NEW.leave_request_id
           AND company_id = NEW.company_id;

        IF NOT FOUND OR request_row.version <> NEW.version OR request_row.status <> NEW.to_status THEN
          RAISE EXCEPTION 'A leave request event must record the request''s current version and status'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.version > 0 THEN
          SELECT to_status INTO previous_status
            FROM timekeeping_leave_request_events
           WHERE leave_request_id = NEW.leave_request_id
             AND company_id = NEW.company_id
             AND version = NEW.version - 1;

          IF previous_status IS NULL OR previous_status IS DISTINCT FROM NEW.from_status THEN
            RAISE EXCEPTION 'A leave request event must continue from the previous recorded status'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        IF NEW.actor_role = 'worker' AND NEW.actor_user_id <> request_row.requested_by_user_id THEN
          RAISE EXCEPTION 'Only the requesting worker can submit, cancel or restore a leave request'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.actor_role = 'reviewer' AND (
          NEW.actor_user_id = request_row.requested_by_user_id
          OR EXISTS (
            SELECT 1 FROM employee_account_links l
             WHERE l.company_id = request_row.company_id
               AND l.employee_id = request_row.employee_id
               AND l.user_id = NEW.actor_user_id
          )
        ) THEN
          RAISE EXCEPTION 'A worker cannot decide their own leave request'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_leave_request_events_insert_guard ON timekeeping_leave_request_events;
      CREATE TRIGGER timekeeping_leave_request_events_insert_guard
        BEFORE INSERT ON timekeeping_leave_request_events
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_leave_request_event_insert();

      CREATE OR REPLACE FUNCTION prevent_timekeeping_leave_request_event_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Leave request history is append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_leave_request_events_append_only ON timekeeping_leave_request_events;
      CREATE TRIGGER timekeeping_leave_request_events_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_leave_request_events
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_leave_request_event_mutation();

      DROP TRIGGER IF EXISTS timekeeping_leave_request_events_no_truncate ON timekeeping_leave_request_events;
      CREATE TRIGGER timekeeping_leave_request_events_no_truncate
        BEFORE TRUNCATE ON timekeeping_leave_request_events
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_leave_request_event_mutation();

      CREATE OR REPLACE FUNCTION guard_timekeeping_scheduled_shift_leave_conflict() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.status <> 'scheduled' THEN
          RETURN NEW;
        END IF;

        PERFORM pg_advisory_xact_lock(hashtextextended(
          'timekeeping_leave_schedule:' || NEW.company_id::text || ':' || NEW.clock_subject_id::text, 0));
        IF EXISTS (
          SELECT 1 FROM timekeeping_leave_requests l
           WHERE l.company_id = NEW.company_id
             AND l.clock_subject_id = NEW.clock_subject_id
             AND l.status = 'approved'
             AND l.starts_at < NEW.ends_at
             AND l.ends_at > NEW.starts_at
        ) THEN
          RAISE EXCEPTION 'Approved leave conflicts with this scheduled shift; change the leave decision first'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_scheduled_shifts_leave_conflict ON timekeeping_scheduled_shifts;
      CREATE TRIGGER timekeeping_scheduled_shifts_leave_conflict
        BEFORE INSERT OR UPDATE ON timekeeping_scheduled_shifts
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_scheduled_shift_leave_conflict();
    SQL
  end
end
