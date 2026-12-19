# frozen_string_literal: true

module TimekeepingAssignmentGuards
  def self.schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_catalog_retention() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping catalog records are retained for historical evidence and cannot be deleted; archive instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.created_by_user_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.created_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping catalog identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_sites_retention ON timekeeping_sites;
      CREATE TRIGGER timekeeping_sites_retention
        BEFORE UPDATE OR DELETE ON timekeeping_sites
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      DROP TRIGGER IF EXISTS timekeeping_sites_no_truncate ON timekeeping_sites;
      CREATE TRIGGER timekeeping_sites_no_truncate
        BEFORE TRUNCATE ON timekeeping_sites
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      DROP TRIGGER IF EXISTS timekeeping_review_groups_retention ON timekeeping_review_groups;
      CREATE TRIGGER timekeeping_review_groups_retention
        BEFORE UPDATE OR DELETE ON timekeeping_review_groups
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      DROP TRIGGER IF EXISTS timekeeping_review_groups_no_truncate ON timekeeping_review_groups;
      CREATE TRIGGER timekeeping_review_groups_no_truncate
        BEFORE TRUNCATE ON timekeeping_review_groups
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      DROP TRIGGER IF EXISTS timekeeping_work_categories_retention ON timekeeping_work_categories;
      CREATE TRIGGER timekeeping_work_categories_retention
        BEFORE UPDATE OR DELETE ON timekeeping_work_categories
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      DROP TRIGGER IF EXISTS timekeeping_work_categories_no_truncate ON timekeeping_work_categories;
      CREATE TRIGGER timekeeping_work_categories_no_truncate
        BEFORE TRUNCATE ON timekeeping_work_categories
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      DROP TRIGGER IF EXISTS timekeeping_schedules_retention ON timekeeping_schedules;
      CREATE TRIGGER timekeeping_schedules_retention
        BEFORE UPDATE OR DELETE ON timekeeping_schedules
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      DROP TRIGGER IF EXISTS timekeeping_schedules_no_truncate ON timekeeping_schedules;
      CREATE TRIGGER timekeeping_schedules_no_truncate
        BEFORE TRUNCATE ON timekeeping_schedules
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_catalog_retention();

      CREATE OR REPLACE FUNCTION protect_timekeeping_assignment_lifecycle() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Timekeeping worker assignments are retained for audit history and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.clock_subject_id, NEW.employee_id,
            NEW.schedule_id, NEW.review_group_id, NEW.version,
            NEW.assigned_by_user_id, NEW.assigned_at, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.clock_subject_id, OLD.employee_id,
            OLD.schedule_id, OLD.review_group_id, OLD.version,
            OLD.assigned_by_user_id, OLD.assigned_at, OLD.created_at) THEN
          RAISE EXCEPTION 'Timekeeping worker assignment facts are immutable; create a new revision instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.status = 'superseded' THEN
          RAISE EXCEPTION 'Superseded timekeeping worker assignments are immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_worker_assignments_lifecycle ON timekeeping_worker_assignments;
      CREATE TRIGGER timekeeping_worker_assignments_lifecycle
        BEFORE UPDATE OR DELETE ON timekeeping_worker_assignments
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_assignment_lifecycle();

      DROP TRIGGER IF EXISTS timekeeping_worker_assignments_no_truncate ON timekeeping_worker_assignments;
      CREATE TRIGGER timekeeping_worker_assignments_no_truncate
        BEFORE TRUNCATE ON timekeeping_worker_assignments
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_assignment_lifecycle();

      CREATE OR REPLACE FUNCTION prevent_timekeeping_assignment_evidence_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Timekeeping assignment choices and work choice evidence are append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_worker_assignment_sites_append_only ON timekeeping_worker_assignment_sites;
      CREATE TRIGGER timekeeping_worker_assignment_sites_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_worker_assignment_sites
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_assignment_evidence_mutation();

      CREATE OR REPLACE FUNCTION guard_timekeeping_assignment_child_insert() RETURNS trigger
      LANGUAGE plpgsql AS $$
      DECLARE
        parent_status text;
      BEGIN
        SELECT status INTO parent_status
          FROM timekeeping_worker_assignments
         WHERE id = NEW.worker_assignment_id
           AND company_id = NEW.company_id
         FOR SHARE;

        IF parent_status IS NULL OR parent_status <> 'active' THEN
          RAISE EXCEPTION 'Cannot add site or work category choices to a superseded worker assignment'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_worker_assignment_sites_active_parent ON timekeeping_worker_assignment_sites;
      CREATE TRIGGER timekeeping_worker_assignment_sites_active_parent
        BEFORE INSERT ON timekeeping_worker_assignment_sites
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_assignment_child_insert();

      DROP TRIGGER IF EXISTS timekeeping_worker_assignment_sites_no_truncate ON timekeeping_worker_assignment_sites;
      CREATE TRIGGER timekeeping_worker_assignment_sites_no_truncate
        BEFORE TRUNCATE ON timekeeping_worker_assignment_sites
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_assignment_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_worker_assignment_categories_append_only ON timekeeping_worker_assignment_categories;
      CREATE TRIGGER timekeeping_worker_assignment_categories_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_worker_assignment_categories
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_assignment_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_worker_assignment_categories_active_parent ON timekeeping_worker_assignment_categories;
      CREATE TRIGGER timekeeping_worker_assignment_categories_active_parent
        BEFORE INSERT ON timekeeping_worker_assignment_categories
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_assignment_child_insert();

      DROP TRIGGER IF EXISTS timekeeping_worker_assignment_categories_no_truncate ON timekeeping_worker_assignment_categories;
      CREATE TRIGGER timekeeping_worker_assignment_categories_no_truncate
        BEFORE TRUNCATE ON timekeeping_worker_assignment_categories
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_assignment_evidence_mutation();

      CREATE OR REPLACE FUNCTION guard_timekeeping_work_choice_punch_facts() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM timekeeping_punches
          WHERE id = NEW.punch_id AND company_id = NEW.company_id
            AND module_switch_id = NEW.module_switch_id AND occurred_at = NEW.recorded_at
            AND work_date = NEW.work_date AND timezone = NEW.timezone
        ) THEN
          RAISE EXCEPTION 'Work choice evidence must match the recorded punch'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_work_choice_records_punch_facts ON timekeeping_work_choice_records;
      CREATE TRIGGER timekeeping_work_choice_records_punch_facts
        BEFORE INSERT ON timekeeping_work_choice_records
        FOR EACH ROW EXECUTE FUNCTION guard_timekeeping_work_choice_punch_facts();

      DROP TRIGGER IF EXISTS timekeeping_work_choice_records_append_only ON timekeeping_work_choice_records;
      CREATE TRIGGER timekeeping_work_choice_records_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_work_choice_records
        FOR EACH ROW EXECUTE FUNCTION prevent_timekeeping_assignment_evidence_mutation();

      DROP TRIGGER IF EXISTS timekeeping_work_choice_records_no_truncate ON timekeeping_work_choice_records;
      CREATE TRIGGER timekeeping_work_choice_records_no_truncate
        BEFORE TRUNCATE ON timekeeping_work_choice_records
        FOR EACH STATEMENT EXECUTE FUNCTION prevent_timekeeping_assignment_evidence_mutation();
    SQL
  end
end
