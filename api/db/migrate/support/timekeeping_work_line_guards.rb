# frozen_string_literal: true

# Retention and append-only guards for practice work lines (p2.03).
# Installed by the migration and re-installed on every schema load through
# DatabaseIntegrity.snapshot_sql.
#
# include_native_ids (p4.04, #996) lets an UPDATE of a work line record its
# native Tax ids (NATIVE_ID_COLUMNS) once, from NULL, and nothing else, and
# only in the Payroll system scope (app.rls_mode = 'system', the crosswalk
# backfill): a company session can't pin an id on its own evidence. Every
# other column stays append-only evidence, and a recorded native id never
# changes. Without it a work line refuses every UPDATE, as before p4.04.
module TimekeepingWorkLineGuards
  TABLES = %w[
    timekeeping_work_detail_settings
    timekeeping_work_logs
    timekeeping_work_log_revisions
    timekeeping_work_lines
  ].freeze
  NATIVE_ID_COLUMNS = %w[native_tax_client_id native_category_id native_task_id].freeze
  NATIVE_ID_FUNCTION_NAME = "protect_timekeeping_work_line_native_ids"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  def self.schema_sql(include_native_ids: false)
    line_function = include_native_ids ? NATIVE_ID_FUNCTION_NAME : "protect_timekeeping_work_line_evidence"
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_timekeeping_work_detail_settings() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Required-detail settings are retained and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.created_at) IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Required-detail settings identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.version <> OLD.version + 1 THEN
          RAISE EXCEPTION 'Required-detail settings version must advance by one'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_work_detail_settings_retention ON timekeeping_work_detail_settings;
      CREATE TRIGGER timekeeping_work_detail_settings_retention
        BEFORE UPDATE OR DELETE ON timekeeping_work_detail_settings
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_work_detail_settings();

      DROP TRIGGER IF EXISTS timekeeping_work_detail_settings_no_truncate ON timekeeping_work_detail_settings;
      CREATE TRIGGER timekeeping_work_detail_settings_no_truncate
        BEFORE TRUNCATE ON timekeeping_work_detail_settings
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_work_detail_settings();

      -- A work log keeps its identity. Only the current revision pointer,
      -- the total, the review stamp and the version move, and an approval
      -- is never taken back.
      CREATE OR REPLACE FUNCTION protect_timekeeping_work_log() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'Work logs are retained evidence and cannot be deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF (NEW.id, NEW.company_id, NEW.clock_subject_id, NEW.employee_id, NEW.kind, NEW.shift_id, NEW.work_date,
            NEW.created_by_user_id, NEW.created_at)
           IS DISTINCT FROM
           (OLD.id, OLD.company_id, OLD.clock_subject_id, OLD.employee_id, OLD.kind, OLD.shift_id, OLD.work_date,
            OLD.created_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'Work log identity is immutable'
            USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.version <> OLD.version + 1 OR NEW.current_revision_number < OLD.current_revision_number THEN
          RAISE EXCEPTION 'Work log version must advance by one and revisions never go back'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.review_status = 'approved'
           AND (NEW.review_status, NEW.reviewed_by_user_id, NEW.reviewed_at)
               IS DISTINCT FROM (OLD.review_status, OLD.reviewed_by_user_id, OLD.reviewed_at) THEN
          RAISE EXCEPTION 'An approved work log keeps its approval'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_work_logs_retention ON timekeeping_work_logs;
      CREATE TRIGGER timekeeping_work_logs_retention
        BEFORE UPDATE OR DELETE ON timekeeping_work_logs
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_work_log();

      DROP TRIGGER IF EXISTS timekeeping_work_logs_no_truncate ON timekeeping_work_logs;
      CREATE TRIGGER timekeeping_work_logs_no_truncate
        BEFORE TRUNCATE ON timekeeping_work_logs
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_work_log();

      CREATE OR REPLACE FUNCTION protect_timekeeping_work_line_evidence() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Work line revisions are append-only evidence and cannot be changed or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS timekeeping_work_log_revisions_append_only ON timekeeping_work_log_revisions;
      CREATE TRIGGER timekeeping_work_log_revisions_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_work_log_revisions
        FOR EACH ROW EXECUTE FUNCTION protect_timekeeping_work_line_evidence();

      DROP TRIGGER IF EXISTS timekeeping_work_log_revisions_no_truncate ON timekeeping_work_log_revisions;
      CREATE TRIGGER timekeeping_work_log_revisions_no_truncate
        BEFORE TRUNCATE ON timekeeping_work_log_revisions
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_work_line_evidence();

      #{native_id_function_sql if include_native_ids}
      DROP TRIGGER IF EXISTS timekeeping_work_lines_append_only ON timekeeping_work_lines;
      CREATE TRIGGER timekeeping_work_lines_append_only
        BEFORE UPDATE OR DELETE ON timekeeping_work_lines
        FOR EACH ROW EXECUTE FUNCTION #{line_function}();

      DROP TRIGGER IF EXISTS timekeeping_work_lines_no_truncate ON timekeeping_work_lines;
      CREATE TRIGGER timekeeping_work_lines_no_truncate
        BEFORE TRUNCATE ON timekeeping_work_lines
        FOR EACH STATEMENT EXECUTE FUNCTION protect_timekeeping_work_line_evidence();
    SQL
  end

  def self.native_id_function_sql
    columns = NATIVE_ID_COLUMNS.map { |column| "'#{column}'" }.join(", ")
    once = NATIVE_ID_COLUMNS.map do |column|
      "(OLD.#{column} IS NOT NULL AND NEW.#{column} IS DISTINCT FROM OLD.#{column})"
    end.join("\n           OR ")
    <<~SQL
      CREATE OR REPLACE FUNCTION #{NATIVE_ID_FUNCTION_NAME}() RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP <> 'UPDATE'
           OR (to_jsonb(NEW) - ARRAY[#{columns}]) IS DISTINCT FROM (to_jsonb(OLD) - ARRAY[#{columns}]) THEN
          RAISE EXCEPTION 'Work line revisions are append-only evidence and cannot be changed or deleted'
            USING ERRCODE = 'check_violation';
        END IF;

        IF COALESCE(current_setting('app.rls_mode', true), '') <> 'system' THEN
          RAISE EXCEPTION 'Only the Payroll system scope records a work line''s native Tax ids'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF #{once} THEN
          RAISE EXCEPTION 'A work line records its native Tax ids once and never changes them'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;
    SQL
  end
  private_class_method :native_id_function_sql
end
