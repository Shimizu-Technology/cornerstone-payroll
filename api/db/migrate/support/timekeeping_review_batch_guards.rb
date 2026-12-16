# frozen_string_literal: true

# Retention and immutability guards for timekeeping_review_batches (p3.09, #882).
# A batch's identity is immutable from creation; its summary snapshot locks once
# finalized; and once undone, the entire record is immutable and retained for
# audit history.
module TimekeepingReviewBatchGuards
  TABLES = %w[
    timekeeping_review_batches
  ].freeze

  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_review_batches() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping review batches are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.module_switch_id, NEW.actor_user_id, NEW.actor_role,
            NEW.review_status, NEW.reason, NEW.action_key, NEW.request_fingerprint,
            NEW.requested_count, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.module_switch_id, OLD.actor_user_id, OLD.actor_role,
            OLD.review_status, OLD.reason, OLD.action_key, OLD.request_fingerprint,
            OLD.requested_count, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping review batch identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.finalized_at IS NOT NULL AND
           (NEW.saved_count, NEW.refused_count, NEW.review_group_ids, NEW.results_snapshot, NEW.finalized_at)
           IS DISTINCT FROM
           (OLD.saved_count, OLD.refused_count, OLD.review_group_ids, OLD.results_snapshot, OLD.finalized_at) THEN
          RAISE EXCEPTION 'Finalized timekeeping review batch summary is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'undone' THEN
          RAISE EXCEPTION 'Undone timekeeping review batches are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.status = 'undone' AND OLD.finalized_at IS NULL THEN
          RAISE EXCEPTION 'Cannot undo a timekeeping review batch before it is finalized'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_review_batches_lifecycle ON timekeeping_review_batches;
      CREATE TRIGGER timekeeping_review_batches_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_review_batches
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_review_batches();

      DROP TRIGGER IF EXISTS timekeeping_review_batches_no_truncate ON timekeeping_review_batches;
      CREATE TRIGGER timekeeping_review_batches_no_truncate
        BEFORE TRUNCATE ON timekeeping_review_batches
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_review_batches();
    SQL
  end
end
