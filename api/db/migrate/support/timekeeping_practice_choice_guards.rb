# frozen_string_literal: true

# Retention and append-only guards for the practice work choice tables.
# Installed by the migration and re-installed on every schema load through
# DatabaseIntegrity.snapshot_sql. Relies on
# prevent_timekeeping_assignment_evidence_mutation() from TimekeepingAssignmentGuards.
module TimekeepingPracticeChoiceGuards
  def self.schema_sql
    <<~SQL
    CREATE OR REPLACE FUNCTION protect_timekeeping_practice_choice_identity() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
        RAISE EXCEPTION 'Practice choices are retained for historical attribution and cannot be deleted; they are archived when Tax retires them'
          USING ERRCODE = 'check_violation';
      END IF;

      IF (NEW.id, NEW.company_id, NEW.source_instance, NEW.kind, NEW.source_id, NEW.first_seen_revision, NEW.created_at)
         IS DISTINCT FROM
         (OLD.id, OLD.company_id, OLD.source_instance, OLD.kind, OLD.source_id, OLD.first_seen_revision, OLD.created_at) THEN
        RAISE EXCEPTION 'Practice choice identity is immutable'
          USING ERRCODE = 'check_violation';
      END IF;

      RETURN NEW;
    END;
    $$;

    DROP TRIGGER IF EXISTS timekeeping_practice_choices_retention ON timekeeping_practice_choices;
    CREATE TRIGGER timekeeping_practice_choices_retention
      BEFORE UPDATE OR DELETE ON timekeeping_practice_choices
      FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_practice_choice_identity();

    DROP TRIGGER IF EXISTS timekeeping_practice_choices_no_truncate ON timekeeping_practice_choices;
    CREATE TRIGGER timekeeping_practice_choices_no_truncate
      BEFORE TRUNCATE ON timekeeping_practice_choices
      FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_practice_choice_identity();

    DROP TRIGGER IF EXISTS timekeeping_work_attributions_append_only ON timekeeping_work_attributions;
    CREATE TRIGGER timekeeping_work_attributions_append_only
      BEFORE UPDATE OR DELETE ON timekeeping_work_attributions
      FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_assignment_evidence_mutation();

    DROP TRIGGER IF EXISTS timekeeping_work_attributions_no_truncate ON timekeeping_work_attributions;
    CREATE TRIGGER timekeeping_work_attributions_no_truncate
      BEFORE TRUNCATE ON timekeeping_work_attributions
      FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_assignment_evidence_mutation();
    SQL
  end
end
