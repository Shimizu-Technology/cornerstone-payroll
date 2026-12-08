# frozen_string_literal: true

require "pg"

# Database guards for the non-payroll Operations Boards and the Daily Task
# Board (#977). Every function here is a SECURITY INVOKER trigger with a
# pinned search_path, so its lookups run under the caller's own Tax RLS: in a
# Tax staff scope another organization's rows are invisible and fail closed.
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   organization_id on every table here; composite (id, organization_id)
#   foreign keys keep every single-row reference inside one organization.
# - protect_practice_operation_legacy_rows (BEFORE INSERT OR UPDATE OR
#   DELETE on the five operations tables): rows with legacy_readonly = true
#   are history migrated from the practice's old system. Only the Tax system
#   scope (the Phase 4 importer) may insert, change or remove them; every
#   other caller is refused, including setting or clearing the flag.
# - enforce_practice_operation_template_task_integrity: dependency IDs and
#   the template both live in the same template and organization, the
#   dependency graph stays acyclic, and an active task never joins a legacy
#   template. It locks the template FOR NO KEY UPDATE, so two concurrent
#   dependency edits can't close a cycle between them.
# - enforce_practice_client_operation_assignment_integrity: an assignment to
#   a payroll-category or migrated template must be legacy_readonly (payroll
#   runs stay on the Payroll Run Board), and excluded task IDs must be the
#   template's own.
# - enforce_practice_operation_cycle_integrity: a cycle's category is its
#   template's, its assignment (if any) is for the same client and
#   template, and a cycle under a migrated template or assignment is itself
#   legacy_readonly. Payroll-category cycles are legacy_readonly by a row
#   check.
# - enforce_practice_operation_task_integrity: dependency IDs are other tasks
#   of the same cycle, acyclic (a dependency edit locks the cycle FOR NO KEY
#   UPDATE); a task in a migrated cycle is itself legacy_readonly; the
#   template task is the cycle template's;
#   starting or completing a task needs every dependency done (locked FOR
#   SHARE), and reopening a done task is refused while a task that depends on
#   it is done. The Tax system scope skips only the ordering rules, so the
#   Phase 4 importer can load history in any row order.
# - enforce_practice_daily_task_integrity: a Daily Task's tax return belongs
#   to its tax client when both are set.
module PracticeOperationsGuards
  OPERATION_TABLES = %w[
    practice_operation_templates practice_operation_template_tasks practice_client_operation_assignments
    practice_operation_cycles practice_operation_tasks
  ].freeze
  DAILY_TABLE = "practice_daily_tasks"
  TABLES = (OPERATION_TABLES + [ DAILY_TABLE ]).freeze

  LEGACY_FUNCTION_NAME = "protect_practice_operation_legacy_rows"
  TEMPLATE_TASK_FUNCTION_NAME = "enforce_practice_operation_template_task_integrity"
  ASSIGNMENT_FUNCTION_NAME = "enforce_practice_client_operation_assignment_integrity"
  CYCLE_FUNCTION_NAME = "enforce_practice_operation_cycle_integrity"
  TASK_FUNCTION_NAME = "enforce_practice_operation_task_integrity"
  DAILY_FUNCTION_NAME = "enforce_practice_daily_task_integrity"
  FUNCTION_NAMES = [
    LEGACY_FUNCTION_NAME, TEMPLATE_TASK_FUNCTION_NAME, ASSIGNMENT_FUNCTION_NAME, CYCLE_FUNCTION_NAME,
    TASK_FUNCTION_NAME, DAILY_FUNCTION_NAME
  ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  # Error prefixes the models and controllers map to refusal codes.
  LEGACY_ERROR = "practice_operation_legacy_readonly"
  PAYROLL_ERROR = "practice_operation_payroll_category_refused"
  DEPENDENCY_ERROR = "practice_operation_dependency_invalid"
  INCOMPLETE_ERROR = "practice_operation_dependencies_incomplete"
  REOPEN_ERROR = "practice_operation_dependents_done"
  REFERENCE_ERROR = "practice_operation_reference_invalid"
  MAX_DEPENDENCIES = 50

  def self.organization_trigger_name(table)
    "#{table}_organization_pinned"
  end

  def self.legacy_trigger_name(table)
    "#{table}_legacy_readonly"
  end

  def self.schema_sql(schema)
    [
      organization_trigger_sql, legacy_sql(schema), template_task_sql(schema), assignment_sql(schema),
      cycle_sql(schema), task_sql(schema), daily_sql(schema)
    ].join("\n")
  end

  def self.organization_trigger_sql
    TABLES.map do |table|
      <<~SQL
        CREATE OR REPLACE TRIGGER #{organization_trigger_name(table)}
          BEFORE UPDATE OF organization_id ON #{table}
          FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();
      SQL
    end.join("\n")
  end

  def self.tax_system_sql(target)
    "COALESCE(current_setting('app.rls_mode', true), '') = 'tax_system' " \
      "AND #{target}.app_try_tax_scope() IS NOT DISTINCT FROM 'system'"
  end

  def self.legacy_sql(schema)
    target = PG::Connection.quote_ident(schema)
    triggers = OPERATION_TABLES.map do |table|
      <<~SQL
        CREATE OR REPLACE TRIGGER #{legacy_trigger_name(table)}
          BEFORE INSERT OR UPDATE OR DELETE ON #{table}
          FOR EACH ROW EXECUTE FUNCTION #{LEGACY_FUNCTION_NAME}();
      SQL
    end
    <<~SQL
      CREATE OR REPLACE FUNCTION #{LEGACY_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF #{tax_system_sql(target)} THEN
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          END IF;
          RETURN NEW;
        END IF;
        IF TG_OP <> 'INSERT' THEN
          IF OLD.legacy_readonly THEN
            RAISE EXCEPTION '#{LEGACY_ERROR}: migrated history on % is read-only', TG_TABLE_NAME
              USING ERRCODE = 'insufficient_privilege';
          END IF;
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          END IF;
        END IF;
        IF NEW.legacy_readonly THEN
          RAISE EXCEPTION '#{LEGACY_ERROR}: only the Tax system scope records migrated history on %', TG_TABLE_NAME
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      #{triggers.join("\n")}
    SQL
  end

  # Array checks shared by template tasks and tasks: no NULLs, no
  # duplicates, at most MAX_DEPENDENCIES, never the row itself.
  def self.dependency_shape_sql(column)
    <<~SQL.strip
      IF cardinality(NEW.#{column}) > #{MAX_DEPENDENCIES} OR array_position(NEW.#{column}, NULL) IS NOT NULL
        OR NEW.id = ANY (NEW.#{column})
        OR cardinality(NEW.#{column}) <> (SELECT count(DISTINCT d) FROM unnest(NEW.#{column}) AS d) THEN
        RAISE EXCEPTION '#{DEPENDENCY_ERROR}: % must list distinct other rows, at most #{MAX_DEPENDENCIES}', '#{column}'
          USING ERRCODE = 'check_violation';
      END IF;
    SQL
      .gsub("\n", "\n  ")
  end

  def self.template_task_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{TEMPLATE_TASK_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_template_legacy boolean;
        v_found integer;
      BEGIN
        SELECT t.legacy_readonly INTO v_template_legacy
        FROM #{target}.practice_operation_templates t
        WHERE t.id = NEW.practice_operation_template_id AND t.organization_id = NEW.organization_id
        FOR NO KEY UPDATE;
        IF v_template_legacy IS NULL THEN
          RAISE EXCEPTION '#{REFERENCE_ERROR}: the template is not in this organization' USING ERRCODE = 'foreign_key_violation';
        END IF;
        IF v_template_legacy AND NOT NEW.legacy_readonly THEN
          RAISE EXCEPTION '#{LEGACY_ERROR}: a migrated template takes only migrated tasks' USING ERRCODE = 'insufficient_privilege';
        END IF;

        #{dependency_shape_sql('dependency_template_task_ids')}
        IF cardinality(NEW.dependency_template_task_ids) = 0 THEN
          RETURN NEW;
        END IF;

        SELECT count(*) INTO v_found
        FROM #{target}.practice_operation_template_tasks tt
        WHERE tt.id = ANY (NEW.dependency_template_task_ids) AND tt.organization_id = NEW.organization_id
          AND tt.practice_operation_template_id = NEW.practice_operation_template_id;
        IF v_found <> cardinality(NEW.dependency_template_task_ids) THEN
          RAISE EXCEPTION '#{DEPENDENCY_ERROR}: dependencies must be tasks of the same template' USING ERRCODE = 'check_violation';
        END IF;

        IF EXISTS (
          WITH RECURSIVE reach(id) AS (
            SELECT unnest(NEW.dependency_template_task_ids)
            UNION
            SELECT d FROM reach r
            JOIN #{target}.practice_operation_template_tasks tt ON tt.id = r.id AND tt.organization_id = NEW.organization_id
            CROSS JOIN LATERAL unnest(tt.dependency_template_task_ids) AS d
            WHERE tt.id <> NEW.id
          )
          SELECT 1 FROM reach WHERE id = NEW.id
        ) THEN
          RAISE EXCEPTION '#{DEPENDENCY_ERROR}: dependencies would form a cycle' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER practice_operation_template_tasks_integrity
        BEFORE INSERT OR UPDATE OF practice_operation_template_id, dependency_template_task_ids, legacy_readonly
        ON practice_operation_template_tasks
        FOR EACH ROW EXECUTE FUNCTION #{TEMPLATE_TASK_FUNCTION_NAME}();
    SQL
  end

  def self.assignment_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{ASSIGNMENT_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_category text;
        v_template_legacy boolean;
        v_found integer;
      BEGIN
        SELECT t.category, t.legacy_readonly INTO v_category, v_template_legacy
        FROM #{target}.practice_operation_templates t
        WHERE t.id = NEW.practice_operation_template_id AND t.organization_id = NEW.organization_id;
        IF v_category IS NULL THEN
          RAISE EXCEPTION '#{REFERENCE_ERROR}: the template is not in this organization' USING ERRCODE = 'foreign_key_violation';
        END IF;
        IF v_category = 'payroll' AND NOT NEW.legacy_readonly THEN
          RAISE EXCEPTION '#{PAYROLL_ERROR}: payroll runs stay on the Payroll Run Board' USING ERRCODE = 'check_violation';
        END IF;
        IF v_template_legacy AND NOT NEW.legacy_readonly THEN
          RAISE EXCEPTION '#{LEGACY_ERROR}: a migrated template takes only migrated assignments' USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF cardinality(NEW.excluded_template_task_ids) > 0 THEN
          SELECT count(DISTINCT tt.id) INTO v_found
          FROM #{target}.practice_operation_template_tasks tt
          WHERE tt.id = ANY (NEW.excluded_template_task_ids) AND tt.organization_id = NEW.organization_id
            AND tt.practice_operation_template_id = NEW.practice_operation_template_id;
          IF v_found <> cardinality(NEW.excluded_template_task_ids)
            OR array_position(NEW.excluded_template_task_ids, NULL) IS NOT NULL THEN
            RAISE EXCEPTION '#{REFERENCE_ERROR}: excluded tasks must be distinct tasks of the template'
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER practice_client_operation_assignments_integrity
        BEFORE INSERT OR UPDATE OF practice_operation_template_id, excluded_template_task_ids, legacy_readonly
        ON practice_client_operation_assignments
        FOR EACH ROW EXECUTE FUNCTION #{ASSIGNMENT_FUNCTION_NAME}();
    SQL
  end

  def self.cycle_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{CYCLE_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_category text;
        v_template_legacy boolean;
        v_assignment_legacy boolean;
      BEGIN
        SELECT t.category, t.legacy_readonly INTO v_category, v_template_legacy
        FROM #{target}.practice_operation_templates t
        WHERE t.id = NEW.practice_operation_template_id AND t.organization_id = NEW.organization_id;
        IF v_category IS DISTINCT FROM NEW.category THEN
          RAISE EXCEPTION '#{REFERENCE_ERROR}: a cycle''s category is its template''s' USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.practice_client_operation_assignment_id IS NOT NULL THEN
          SELECT a.legacy_readonly INTO v_assignment_legacy
          FROM #{target}.practice_client_operation_assignments a
          WHERE a.id = NEW.practice_client_operation_assignment_id AND a.organization_id = NEW.organization_id
            AND a.tax_client_id = NEW.tax_client_id AND a.practice_operation_template_id = NEW.practice_operation_template_id;
          IF v_assignment_legacy IS NULL THEN
            RAISE EXCEPTION '#{REFERENCE_ERROR}: the assignment is for another client or template' USING ERRCODE = 'check_violation';
          END IF;
        END IF;
        IF (v_template_legacy OR coalesce(v_assignment_legacy, false)) AND NOT NEW.legacy_readonly THEN
          RAISE EXCEPTION '#{LEGACY_ERROR}: a migrated template or assignment takes only migrated cycles'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER practice_operation_cycles_integrity
        BEFORE INSERT OR UPDATE OF practice_operation_template_id, practice_client_operation_assignment_id, tax_client_id, category,
          legacy_readonly
        ON practice_operation_cycles
        FOR EACH ROW EXECUTE FUNCTION #{CYCLE_FUNCTION_NAME}();
    SQL
  end

  def self.task_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{TASK_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_template_id bigint;
        v_cycle_legacy boolean;
        v_found integer;
        v_done integer;
        v_moved boolean;
      BEGIN
        IF TG_OP = 'INSERT' THEN
          v_moved := cardinality(NEW.dependency_task_ids) > 0;
        ELSE
          v_moved := OLD.dependency_task_ids IS DISTINCT FROM NEW.dependency_task_ids
            OR OLD.practice_operation_cycle_id IS DISTINCT FROM NEW.practice_operation_cycle_id;
        END IF;
        -- A dependency edit locks the cycle, so two edits can't close a loop
        -- between them; a status change only locks the dependencies below.
        IF v_moved THEN
          SELECT c.practice_operation_template_id, c.legacy_readonly INTO v_template_id, v_cycle_legacy
          FROM #{target}.practice_operation_cycles c
          WHERE c.id = NEW.practice_operation_cycle_id AND c.organization_id = NEW.organization_id
          FOR NO KEY UPDATE;
        ELSE
          SELECT c.practice_operation_template_id, c.legacy_readonly INTO v_template_id, v_cycle_legacy
          FROM #{target}.practice_operation_cycles c
          WHERE c.id = NEW.practice_operation_cycle_id AND c.organization_id = NEW.organization_id;
        END IF;
        IF v_template_id IS NULL THEN
          RAISE EXCEPTION '#{REFERENCE_ERROR}: the cycle is not in this organization' USING ERRCODE = 'foreign_key_violation';
        END IF;
        IF v_cycle_legacy AND NOT NEW.legacy_readonly THEN
          RAISE EXCEPTION '#{LEGACY_ERROR}: a migrated cycle takes only migrated tasks' USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF NEW.practice_operation_template_task_id IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM #{target}.practice_operation_template_tasks tt
          WHERE tt.id = NEW.practice_operation_template_task_id AND tt.organization_id = NEW.organization_id
            AND tt.practice_operation_template_id = v_template_id
        ) THEN
          RAISE EXCEPTION '#{REFERENCE_ERROR}: the template task is not the cycle template''s' USING ERRCODE = 'check_violation';
        END IF;

        #{dependency_shape_sql('dependency_task_ids')}
        IF cardinality(NEW.dependency_task_ids) > 0 THEN
          SELECT count(*), count(*) FILTER (WHERE t.status = 'done') INTO v_found, v_done
          FROM (
            SELECT ot.status FROM #{target}.practice_operation_tasks ot
            WHERE ot.id = ANY (NEW.dependency_task_ids) AND ot.organization_id = NEW.organization_id
              AND ot.practice_operation_cycle_id = NEW.practice_operation_cycle_id
            ORDER BY ot.id
            FOR SHARE
          ) t;
          IF v_found <> cardinality(NEW.dependency_task_ids) THEN
            RAISE EXCEPTION '#{DEPENDENCY_ERROR}: dependencies must be tasks of the same cycle' USING ERRCODE = 'check_violation';
          END IF;
          IF EXISTS (
            WITH RECURSIVE reach(id) AS (
              SELECT unnest(NEW.dependency_task_ids)
              UNION
              SELECT d FROM reach r
              JOIN #{target}.practice_operation_tasks ot ON ot.id = r.id AND ot.organization_id = NEW.organization_id
              CROSS JOIN LATERAL unnest(ot.dependency_task_ids) AS d
              WHERE ot.id <> NEW.id
            )
            SELECT 1 FROM reach WHERE id = NEW.id
          ) THEN
            RAISE EXCEPTION '#{DEPENDENCY_ERROR}: dependencies would form a cycle' USING ERRCODE = 'check_violation';
          END IF;
        ELSE
          v_found := 0;
          v_done := 0;
        END IF;

        IF #{tax_system_sql(target)} THEN
          RETURN NEW;
        END IF;

        IF TG_OP = 'INSERT' THEN
          v_moved := true;
        ELSE
          v_moved := OLD.status IS DISTINCT FROM NEW.status OR OLD.dependency_task_ids IS DISTINCT FROM NEW.dependency_task_ids;
        END IF;
        IF v_moved AND NEW.status IN ('in_progress', 'done') AND v_done < v_found THEN
          RAISE EXCEPTION '#{INCOMPLETE_ERROR}: every dependency must be done first' USING ERRCODE = 'check_violation';
        END IF;

        IF TG_OP = 'UPDATE' THEN
          IF OLD.status = 'done' AND NEW.status <> 'done' AND EXISTS (
            SELECT 1 FROM #{target}.practice_operation_tasks ot
            WHERE ot.organization_id = NEW.organization_id AND ot.practice_operation_cycle_id = NEW.practice_operation_cycle_id
              AND ot.id <> NEW.id AND NEW.id = ANY (ot.dependency_task_ids) AND ot.status = 'done'
          ) THEN
            RAISE EXCEPTION '#{REOPEN_ERROR}: reopen the tasks that depend on this one first' USING ERRCODE = 'check_violation';
          END IF;
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER practice_operation_tasks_integrity
        BEFORE INSERT OR UPDATE OF practice_operation_cycle_id, practice_operation_template_task_id, dependency_task_ids, status,
          legacy_readonly
        ON practice_operation_tasks
        FOR EACH ROW EXECUTE FUNCTION #{TASK_FUNCTION_NAME}();
    SQL
  end

  def self.daily_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{DAILY_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF NEW.tax_return_id IS NOT NULL AND NEW.tax_client_id IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM #{target}.tax_returns r
          WHERE r.id = NEW.tax_return_id AND r.organization_id = NEW.organization_id AND r.tax_client_id = NEW.tax_client_id
        ) THEN
          RAISE EXCEPTION '#{REFERENCE_ERROR}: the tax return belongs to another client' USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER practice_daily_tasks_integrity
        BEFORE INSERT OR UPDATE OF tax_client_id, tax_return_id ON #{DAILY_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{DAILY_FUNCTION_NAME}();
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP TRIGGER IF EXISTS practice_daily_tasks_integrity ON #{target}.#{DAILY_TABLE};",
      "DROP TRIGGER IF EXISTS practice_operation_tasks_integrity ON #{target}.practice_operation_tasks;",
      "DROP TRIGGER IF EXISTS practice_operation_cycles_integrity ON #{target}.practice_operation_cycles;",
      "DROP TRIGGER IF EXISTS practice_client_operation_assignments_integrity ON #{target}.practice_client_operation_assignments;",
      "DROP TRIGGER IF EXISTS practice_operation_template_tasks_integrity ON #{target}.practice_operation_template_tasks;",
      *OPERATION_TABLES.map { |table| "DROP TRIGGER IF EXISTS #{legacy_trigger_name(table)} ON #{target}.#{table};" },
      *TABLES.map { |table| "DROP TRIGGER IF EXISTS #{organization_trigger_name(table)} ON #{target}.#{table};" },
      *FUNCTION_NAMES.reverse.map { |name| "DROP FUNCTION IF EXISTS #{target}.#{name}();" }
    ].join("\n")
  end
end
