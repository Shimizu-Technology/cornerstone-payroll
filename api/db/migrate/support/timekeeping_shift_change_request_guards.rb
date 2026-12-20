# frozen_string_literal: true

# Guards for timekeeping_shift_change_requests (AP-6): a worker's withdrawal
# of their own pending manual entry, or their request to change a pending
# completed shift.
#
# - Rows are never deleted or truncated.
# - A withdrawal row is written once, already final, and only for a shift the
#   same statement has just marked 'withdrawn'.
# - A change request is written 'pending' for a completed shift and may move
#   once to 'approved', 'rejected' or 'cancelled'. Only the decision columns
#   (and updated_at) change, so what the worker asked for stays as asked.
module TimekeepingShiftChangeRequestGuards
  DECISION_COLUMNS = %w[
    status decided_by_user_id decided_at decision_reason decision_action_key decision_fingerprint
    shift_correction_id updated_at
  ].freeze

  def self.schema_sql
    decision_columns = DECISION_COLUMNS.map { |column| "'#{column}'" }.join(", ")

    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_shift_change_request() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        shift_status text;
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Shift change requests are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF TG_OP = 'INSERT' THEN
          SELECT status INTO shift_status
            FROM timekeeping_shifts
           WHERE id = NEW.shift_id
             AND company_id = NEW.company_id
             AND clock_subject_id = NEW.clock_subject_id
             FOR SHARE;

          IF NEW.kind = 'withdrawal' AND shift_status IS DISTINCT FROM 'withdrawn' THEN
            RAISE EXCEPTION 'A withdrawal record needs its shift to be withdrawn first'
              USING ERRCODE = 'check_violation';
          END IF;

          IF NEW.kind = 'change' AND (shift_status IS DISTINCT FROM 'completed' OR NEW.status <> 'pending') THEN
            RAISE EXCEPTION 'A change request starts pending on a completed shift'
              USING ERRCODE = 'check_violation';
          END IF;

          RETURN NEW;
        END IF;

        IF OLD.status <> 'pending' THEN
          RAISE EXCEPTION 'A decided shift change request is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.status NOT IN ('approved', 'rejected', 'cancelled') THEN
          RAISE EXCEPTION 'A pending shift change request can only be approved, rejected or cancelled'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (to_jsonb(NEW) - ARRAY[#{decision_columns}])
           IS DISTINCT FROM
           (to_jsonb(OLD) - ARRAY[#{decision_columns}]) THEN
          RAISE EXCEPTION 'What the worker asked for in a shift change request cannot change'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shift_change_requests_lifecycle ON timekeeping_shift_change_requests;
      CREATE TRIGGER timekeeping_shift_change_requests_lifecycle
        BEFORE INSERT OR UPDATE OR DELETE ON timekeeping_shift_change_requests
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_shift_change_request();

      DROP TRIGGER IF EXISTS timekeeping_shift_change_requests_no_truncate ON timekeeping_shift_change_requests;
      CREATE TRIGGER timekeeping_shift_change_requests_no_truncate
        BEFORE TRUNCATE ON timekeeping_shift_change_requests
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_shift_change_request();
    SQL
  end
end
