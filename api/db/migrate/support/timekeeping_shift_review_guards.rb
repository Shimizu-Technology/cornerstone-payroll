# frozen_string_literal: true

module TimekeepingShiftReviewGuards
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_review_group_reviewer_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        group_status text;
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping review group reviewer assignments are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF TG_OP = 'INSERT' THEN
          SELECT status INTO group_status
            FROM timekeeping_review_groups
           WHERE id = NEW.review_group_id
             AND company_id = NEW.company_id
           FOR SHARE;

          IF group_status IS NULL OR group_status <> 'active' THEN
            RAISE EXCEPTION 'Cannot assign a reviewer to an archived or missing review group'
              USING ERRCODE = 'check_violation';
          END IF;

          RETURN NEW;
        END IF;

        IF (NEW.id, NEW.company_id, NEW.review_group_id, NEW.user_id,
            NEW.assigned_by_user_id, NEW.assigned_at, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.review_group_id, OLD.user_id,
            OLD.assigned_by_user_id, OLD.assigned_at, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping review group reviewer identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'revoked' THEN
          RAISE EXCEPTION 'Revoked timekeeping review group reviewer assignments are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_review_group_reviewers_lifecycle ON timekeeping_review_group_reviewers;
      CREATE TRIGGER timekeeping_review_group_reviewers_lifecycle
        BEFORE INSERT OR UPDATE OR DELETE ON timekeeping_review_group_reviewers
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_review_group_reviewer_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_review_group_reviewers_no_truncate ON timekeeping_review_group_reviewers;
      CREATE TRIGGER timekeeping_review_group_reviewers_no_truncate
        BEFORE TRUNCATE ON timekeeping_review_group_reviewers
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_review_group_reviewer_lifecycle();

      CREATE OR REPLACE FUNCTION prevent_timekeeping_shift_review_evidence_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Timekeeping shift corrections and review decisions are append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shift_corrections_append_only ON timekeeping_shift_corrections;
      CREATE TRIGGER timekeeping_shift_corrections_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_shift_corrections
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_shift_review_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_shift_corrections_no_truncate ON timekeeping_shift_corrections;
      CREATE TRIGGER timekeeping_shift_corrections_no_truncate
        BEFORE TRUNCATE ON timekeeping_shift_corrections
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_shift_review_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_shift_review_decisions_append_only ON timekeeping_shift_review_decisions;
      CREATE TRIGGER timekeeping_shift_review_decisions_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_shift_review_decisions
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_shift_review_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_shift_review_decisions_no_truncate ON timekeeping_shift_review_decisions;
      CREATE TRIGGER timekeeping_shift_review_decisions_no_truncate
        BEFORE TRUNCATE ON timekeeping_shift_review_decisions
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_shift_review_evidence_mutation();

      CREATE OR REPLACE FUNCTION enforce_timekeeping_shift_correction_lineage() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        prior_revision integer;
      BEGIN
        IF NEW.revision_number > 1 THEN
          SELECT revision_number INTO prior_revision
            FROM timekeeping_shift_corrections
           WHERE id = NEW.supersedes_correction_id
             AND company_id = NEW.company_id
             AND shift_id = NEW.shift_id
           FOR SHARE;

          IF prior_revision IS NULL OR prior_revision <> NEW.revision_number - 1 THEN
            RAISE EXCEPTION 'Shift correction revision must supersede the immediate prior revision for the same tenant and shift'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shift_corrections_lineage ON timekeeping_shift_corrections;
      CREATE TRIGGER timekeeping_shift_corrections_lineage
        BEFORE INSERT ON timekeeping_shift_corrections
        FOR EACH ROW EXECUTE FUNCTION enforce_timekeeping_shift_correction_lineage();

      CREATE OR REPLACE FUNCTION enforce_timekeeping_shift_review_decision_lineage() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        prior_decision integer;
      BEGIN
        IF NEW.decision_number > 1 THEN
          SELECT decision_number INTO prior_decision
            FROM timekeeping_shift_review_decisions
           WHERE id = NEW.supersedes_decision_id
             AND company_id = NEW.company_id
             AND shift_id = NEW.shift_id
           FOR SHARE;

          IF prior_decision IS NULL OR prior_decision <> NEW.decision_number - 1 THEN
            RAISE EXCEPTION 'Shift review decision must supersede the immediate prior decision for the same tenant and shift'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_shift_review_decisions_lineage ON timekeeping_shift_review_decisions;
      CREATE TRIGGER timekeeping_shift_review_decisions_lineage
        BEFORE INSERT ON timekeeping_shift_review_decisions
        FOR EACH ROW EXECUTE FUNCTION enforce_timekeeping_shift_review_decision_lineage();
    SQL
  end
end
