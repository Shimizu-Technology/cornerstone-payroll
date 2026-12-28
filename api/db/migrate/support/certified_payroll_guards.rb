# frozen_string_literal: true

require "pg"

# Certified payroll (docs/certified-payroll/BUILD_PLAN.md §1.2).
#
# certified_payroll_rule_sets (CP-0.2) is append-only: a change to a regime's
# statutory parameters is a new version, never an edit, because frozen
# calculation lines record the version they used. The only change allowed
# after insert is closing an open-ended version once (effective_to from NULL
# to a date), so the next version can start the day after; every other column
# must stay as it was. Rows are never deleted or truncated.
#
# Privilege layer: PUBLIC holds nothing and payroll_app holds SELECT only, so
# the runtime role can't add or change versions even though
# db/rls_runtime_role.sql grants it writes on every table (and re-revokes
# them for this table). New versions arrive by migration, as the owner role.
#
# certified_payroll_projects and certified_payroll_classifications (CP-0.3) are
# archived, never deleted, and keep their identity (id, company, creator,
# created_at). certified_payroll_project_regimes keep the project and regime
# they were created for (a different regime is a new row) and can be removed
# only until a later table references them, which the foreign keys of those
# tables enforce. None of the three can be truncated.
#
# certified_payroll_wage_determinations and certified_payroll_wd_rates (CP-0.4):
# a wage determination revision keeps its project and regime layer, belongs to
# a layer whose window contains it, and is kept, never deleted or truncated. A
# layer can't change its dates so that it no longer contains one of its
# determinations, and a layer with a determination can't be deleted (the
# foreign key). A rate keeps its determination and classification (a different
# classification is a new row) and can't be truncated. CP-1.3a extends these
# guards to determinations and rates a frozen calculation line used.
module CertifiedPayrollGuards
  TABLE = "certified_payroll_rule_sets"
  TRIGGER_FUNCTION_NAME = "protect_certified_payroll_rule_sets"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  PROJECT_TRIGGER_FUNCTION_NAMES = %w[
    protect_certified_payroll_projects
    protect_certified_payroll_project_regimes
    protect_certified_payroll_classifications
  ].freeze

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{TRIGGER_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'UPDATE' AND OLD.effective_to IS NULL AND NEW.effective_to IS NOT NULL
          AND (to_jsonb(NEW) - 'effective_to' - 'updated_at') = (to_jsonb(OLD) - 'effective_to' - 'updated_at') THEN
          RETURN NEW;
        END IF;
        RAISE EXCEPTION 'certified_payroll_rule_sets are append-only; add a new version instead'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_rule_sets_append_only ON #{TABLE};
      CREATE TRIGGER certified_payroll_rule_sets_append_only
        BEFORE UPDATE OR DELETE ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TRIGGER_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS certified_payroll_rule_sets_no_truncate ON #{TABLE};
      CREATE TRIGGER certified_payroll_rule_sets_no_truncate
        BEFORE TRUNCATE ON #{TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{TRIGGER_FUNCTION_NAME}();

      REVOKE ALL ON TABLE #{target}.#{TABLE} FROM PUBLIC;

      DO $certified_payroll_rule_set_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE #{target}.#{TABLE} FROM payroll_app;
          GRANT SELECT ON TABLE #{target}.#{TABLE} TO payroll_app;
        END IF;
      END;
      $certified_payroll_rule_set_grants$;
    SQL
  end

  def self.drop_sql
    <<~SQL
      DROP FUNCTION IF EXISTS #{TRIGGER_FUNCTION_NAME}();
    SQL
  end

  # retention_lock (CP-1.8a): a project or wage determination DELETE is left to
  # the retention lock trigger (CertifiedPayrollRetentionGuards), which refuses
  # it until the project's retention date has passed. TRUNCATE stays refused.
  def self.project_schema_sql(retention_lock: false)
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_certified_payroll_projects()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN#{retention_delete_pass(retention_lock)}
          RAISE EXCEPTION 'certified_payroll_projects are archived, never deleted'
            USING ERRCODE = 'check_violation';
        END IF;
        IF (NEW.id, NEW.company_id, NEW.created_by_user_id, NEW.created_at)
          IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.created_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'certified_payroll_projects keep their company and creator'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_projects_retention ON certified_payroll_projects;
      CREATE TRIGGER certified_payroll_projects_retention
        BEFORE UPDATE OR DELETE ON certified_payroll_projects
        FOR EACH ROW EXECUTE FUNCTION protect_certified_payroll_projects();

      DROP TRIGGER IF EXISTS certified_payroll_projects_no_truncate ON certified_payroll_projects;
      CREATE TRIGGER certified_payroll_projects_no_truncate
        BEFORE TRUNCATE ON certified_payroll_projects
        FOR EACH STATEMENT EXECUTE FUNCTION protect_certified_payroll_projects();

      CREATE OR REPLACE FUNCTION protect_certified_payroll_project_regimes()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'TRUNCATE' THEN
          RAISE EXCEPTION 'certified_payroll_project_regimes cannot be truncated'
            USING ERRCODE = 'check_violation';
        END IF;
        IF TG_OP = 'DELETE' THEN
          RETURN OLD;
        END IF;
        IF (NEW.id, NEW.company_id, NEW.project_id, NEW.regime_key, NEW.created_by_user_id, NEW.created_at)
          IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.project_id, OLD.regime_key, OLD.created_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'a certified payroll project regime keeps its project and regime; add a new layer instead'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_project_regimes_identity ON certified_payroll_project_regimes;
      CREATE TRIGGER certified_payroll_project_regimes_identity
        BEFORE UPDATE OR DELETE ON certified_payroll_project_regimes
        FOR EACH ROW EXECUTE FUNCTION protect_certified_payroll_project_regimes();

      DROP TRIGGER IF EXISTS certified_payroll_project_regimes_no_truncate ON certified_payroll_project_regimes;
      CREATE TRIGGER certified_payroll_project_regimes_no_truncate
        BEFORE TRUNCATE ON certified_payroll_project_regimes
        FOR EACH STATEMENT EXECUTE FUNCTION protect_certified_payroll_project_regimes();

      CREATE OR REPLACE FUNCTION protect_certified_payroll_classifications()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
          RAISE EXCEPTION 'certified_payroll_classifications are archived, never deleted'
            USING ERRCODE = 'check_violation';
        END IF;
        IF (NEW.id, NEW.company_id, NEW.created_by_user_id, NEW.created_at)
          IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.created_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'certified_payroll_classifications keep their company and creator'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_classifications_retention ON certified_payroll_classifications;
      CREATE TRIGGER certified_payroll_classifications_retention
        BEFORE UPDATE OR DELETE ON certified_payroll_classifications
        FOR EACH ROW EXECUTE FUNCTION protect_certified_payroll_classifications();

      DROP TRIGGER IF EXISTS certified_payroll_classifications_no_truncate ON certified_payroll_classifications;
      CREATE TRIGGER certified_payroll_classifications_no_truncate
        BEFORE TRUNCATE ON certified_payroll_classifications
        FOR EACH STATEMENT EXECUTE FUNCTION protect_certified_payroll_classifications();
    SQL
  end

  def self.retention_delete_pass(retention_lock)
    retention_lock ? "\n  IF TG_OP = 'DELETE' THEN\n    RETURN OLD;\n  END IF;" : ""
  end

  def self.drop_project_sql
    PROJECT_TRIGGER_FUNCTION_NAMES.map { |name| "DROP FUNCTION IF EXISTS #{name}();" }.join("\n")
  end

  WD_TABLE = "certified_payroll_wage_determinations"
  RATE_TABLE = "certified_payroll_wd_rates"
  REGIME_TABLE = "certified_payroll_project_regimes"
  WD_TRIGGER_FUNCTION_NAMES = %w[
    protect_certified_payroll_wage_determinations
    protect_certified_payroll_wd_rates
    keep_certified_payroll_regime_wd_coverage
  ].freeze
  REGIME_COVERAGE_TRIGGER = "certified_payroll_project_regimes_wd_coverage"
  # The regimes that are backed by a wage determination, and the source each takes.
  WD_SOURCE_BY_REGIME = {
    "federal_dbra" => "sam_dba",
    "govguam_5gca_5801" => "sam_sca_govguam",
    "govguam_ch55" => "gdol_ch55"
  }.freeze

  # The functions read the regime and determination tables by schema-qualified
  # name because their search_path is pinned.
  def self.wd_schema_sql(schema, retention_lock: false)
    target = PG::Connection.quote_ident(schema)
    source_case = WD_SOURCE_BY_REGIME.map { |regime, source| "WHEN '#{regime}' THEN '#{source}'" }.join(" ")
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_certified_payroll_wage_determinations()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_regime_key text;
        v_layer_start date;
        v_layer_end date;
        v_layer_project bigint;
        v_expected_source text;
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN#{retention_delete_pass(retention_lock)}
          RAISE EXCEPTION 'certified_payroll_wage_determinations are kept, never deleted; add a revision instead'
            USING ERRCODE = 'check_violation';
        END IF;
        IF TG_OP = 'UPDATE' AND (NEW.id, NEW.company_id, NEW.project_id, NEW.project_regime_id, NEW.created_by_user_id, NEW.created_at)
          IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.project_id, OLD.project_regime_id, OLD.created_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'a wage determination keeps its project, regime layer and creator'
            USING ERRCODE = 'check_violation';
        END IF;

        -- FOR SHARE makes a concurrent change to the layer's dates wait for this
        -- statement, and the layer trigger below sees this row once it commits.
        SELECT regime_key, effective_on, ends_on, project_id
          INTO v_regime_key, v_layer_start, v_layer_end, v_layer_project
          FROM #{target}.#{REGIME_TABLE} WHERE id = NEW.project_regime_id AND company_id = NEW.company_id FOR SHARE;
        IF NOT FOUND OR v_layer_project IS DISTINCT FROM NEW.project_id THEN
          RAISE EXCEPTION 'a wage determination belongs to a regime layer of its own project'
            USING ERRCODE = 'check_violation';
        END IF;
        -- Assigned first: a CASE inside an IF condition would end the condition at its THEN.
        v_expected_source := CASE v_regime_key #{source_case} END;
        IF NEW.wd_source_type IS DISTINCT FROM v_expected_source THEN
          RAISE EXCEPTION 'a % layer can''t hold this kind of wage determination', v_regime_key
            USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.effective_on < v_layer_start
          OR (v_layer_end IS NOT NULL AND (NEW.effective_on > v_layer_end OR NEW.ends_on > v_layer_end)) THEN
          RAISE EXCEPTION 'a wage determination must fall inside its regime layer''s dates'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_wage_determinations_guard ON #{WD_TABLE};
      CREATE TRIGGER certified_payroll_wage_determinations_guard
        BEFORE INSERT OR UPDATE OR DELETE ON #{WD_TABLE}
        FOR EACH ROW EXECUTE FUNCTION protect_certified_payroll_wage_determinations();

      DROP TRIGGER IF EXISTS certified_payroll_wage_determinations_no_truncate ON #{WD_TABLE};
      CREATE TRIGGER certified_payroll_wage_determinations_no_truncate
        BEFORE TRUNCATE ON #{WD_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION protect_certified_payroll_wage_determinations();

      CREATE OR REPLACE FUNCTION protect_certified_payroll_wd_rates()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'TRUNCATE' THEN
          RAISE EXCEPTION 'certified_payroll_wd_rates cannot be truncated'
            USING ERRCODE = 'check_violation';
        END IF;
        IF TG_OP = 'DELETE' THEN
          RETURN OLD;
        END IF;
        IF (NEW.id, NEW.company_id, NEW.wage_determination_id, NEW.classification_id, NEW.created_by_user_id, NEW.created_at)
          IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.wage_determination_id, OLD.classification_id, OLD.created_by_user_id, OLD.created_at) THEN
          RAISE EXCEPTION 'a wage determination rate keeps its determination and classification; add a new rate instead'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_wd_rates_identity ON #{RATE_TABLE};
      CREATE TRIGGER certified_payroll_wd_rates_identity
        BEFORE UPDATE OR DELETE ON #{RATE_TABLE}
        FOR EACH ROW EXECUTE FUNCTION protect_certified_payroll_wd_rates();

      DROP TRIGGER IF EXISTS certified_payroll_wd_rates_no_truncate ON #{RATE_TABLE};
      CREATE TRIGGER certified_payroll_wd_rates_no_truncate
        BEFORE TRUNCATE ON #{RATE_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION protect_certified_payroll_wd_rates();

      CREATE OR REPLACE FUNCTION keep_certified_payroll_regime_wd_coverage()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_wd_number text;
        v_modification text;
      BEGIN
        IF NEW.effective_on IS NOT DISTINCT FROM OLD.effective_on AND NEW.ends_on IS NOT DISTINCT FROM OLD.ends_on THEN
          RETURN NEW;
        END IF;
        -- An open-ended determination runs to the end of its layer, so only a
        -- determination that starts before the layer, starts after its end, or
        -- ends after its end is left uncovered.
        SELECT wd_number, modification_number INTO v_wd_number, v_modification
          FROM #{target}.#{WD_TABLE} wd
          WHERE wd.project_regime_id = NEW.id
            AND (wd.effective_on < NEW.effective_on
              OR (NEW.ends_on IS NOT NULL AND (wd.effective_on > NEW.ends_on OR wd.ends_on > NEW.ends_on)))
          ORDER BY wd.effective_on, wd.id LIMIT 1;
        IF FOUND THEN
          RAISE EXCEPTION 'a regime layer must keep covering its wage determinations (% mod %)', v_wd_number, v_modification
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS #{REGIME_COVERAGE_TRIGGER} ON #{REGIME_TABLE};
      CREATE TRIGGER #{REGIME_COVERAGE_TRIGGER}
        BEFORE UPDATE OF effective_on, ends_on ON #{REGIME_TABLE}
        FOR EACH ROW EXECUTE FUNCTION keep_certified_payroll_regime_wd_coverage();
    SQL
  end

  def self.drop_wd_sql
    <<~SQL
      DROP TRIGGER IF EXISTS #{REGIME_COVERAGE_TRIGGER} ON #{REGIME_TABLE};
      #{WD_TRIGGER_FUNCTION_NAMES.map { |name| "DROP FUNCTION IF EXISTS #{name}();" }.join("\n")}
    SQL
  end

  TIME_ENTRY_TABLE = "certified_payroll_time_entries"
  TIME_ENTRY_TRIGGER_FUNCTION_NAME = "protect_certified_payroll_time_entries"
  # Entries can change only while their pay period is open. Anything past
  # calculated (approved, committed, retired history) or a voided period is locked.
  OPEN_PAY_PERIOD_STATUSES = %w[draft calculated].freeze
  TIME_ENTRY_LOCKED_MESSAGE = "certified hours are locked once the pay period is approved or committed; unapprove it first"

  # certified_payroll_time_entries (CP-1.1): the hours input. The trigger reads
  # the pay period's current status on every insert, update and delete, so
  # unapproving a period reopens its entries and approving one closes them.
  # FOR SHARE on the pay period row makes a concurrent approve, commit or void
  # (which update that row) wait for the entry write, and the entry write wait
  # for them. An entry keeps its pay period and employee, and its work date
  # stays inside the pay period. The table can't be truncated.
  def self.time_entry_schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    open_statuses = OPEN_PAY_PERIOD_STATUSES.map { |status| "'#{status}'" }.join(", ")
    <<~SQL
      CREATE OR REPLACE FUNCTION #{TIME_ENTRY_TRIGGER_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_row record;
        v_status text;
        v_correction text;
        v_start date;
        v_end date;
      BEGIN
        IF TG_OP = 'TRUNCATE' THEN
          RAISE EXCEPTION 'certified_payroll_time_entries cannot be truncated'
            USING ERRCODE = 'check_violation';
        END IF;
        IF TG_OP = 'UPDATE' AND (NEW.id, NEW.company_id, NEW.pay_period_id, NEW.employee_id, NEW.created_at)
          IS DISTINCT FROM (OLD.id, OLD.company_id, OLD.pay_period_id, OLD.employee_id, OLD.created_at) THEN
          RAISE EXCEPTION 'a certified time entry keeps its pay period and employee; remove it and add a new one instead'
            USING ERRCODE = 'check_violation';
        END IF;

        IF TG_OP = 'DELETE' THEN
          v_row := OLD;
        ELSE
          v_row := NEW;
        END IF;
        SELECT status, correction_status, start_date, end_date INTO v_status, v_correction, v_start, v_end
          FROM #{target}.pay_periods WHERE id = v_row.pay_period_id AND company_id = v_row.company_id FOR SHARE;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'a certified time entry belongs to a pay period of its own company'
            USING ERRCODE = 'check_violation';
        END IF;
        -- A NULL status is not open.
        IF NOT coalesce(v_status IN (#{open_statuses}), false) OR v_correction IS NOT DISTINCT FROM 'voided' THEN
          RAISE EXCEPTION '#{TIME_ENTRY_LOCKED_MESSAGE}'
            USING ERRCODE = 'check_violation';
        END IF;
        IF TG_OP = 'DELETE' THEN
          RETURN OLD;
        END IF;
        IF NEW.work_date < v_start OR NEW.work_date > v_end THEN
          RAISE EXCEPTION 'a certified time entry''s work date must fall inside its pay period'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      DROP TRIGGER IF EXISTS certified_payroll_time_entries_guard ON #{TIME_ENTRY_TABLE};
      CREATE TRIGGER certified_payroll_time_entries_guard
        BEFORE INSERT OR UPDATE OR DELETE ON #{TIME_ENTRY_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TIME_ENTRY_TRIGGER_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS certified_payroll_time_entries_no_truncate ON #{TIME_ENTRY_TABLE};
      CREATE TRIGGER certified_payroll_time_entries_no_truncate
        BEFORE TRUNCATE ON #{TIME_ENTRY_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{TIME_ENTRY_TRIGGER_FUNCTION_NAME}();
    SQL
  end

  def self.drop_time_entry_sql
    "DROP FUNCTION IF EXISTS #{TIME_ENTRY_TRIGGER_FUNCTION_NAME}();"
  end

  CCPWR_TABLE = "guam_ccpwr_schedules"
  CCPWR_TRIGGER_FUNCTION_NAME = "protect_guam_ccpwr_schedules"

  # guam_ccpwr_schedules (CP-4.1) is append-only global reference data, matching
  # certified_payroll_rule_sets: a biennial GDOL update is a new version, never
  # an edit, because frozen calculation lines record the schedule row used. The
  # only change allowed after insert is closing an open-ended version once
  # (effective_to from NULL to a date); every other column must stay as it was.
  # Rows are never deleted or truncated. PUBLIC holds nothing and payroll_app
  # holds SELECT only; new schedules arrive by migration as the owner role.
  def self.ccpwr_schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{CCPWR_TRIGGER_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'UPDATE' AND OLD.effective_to IS NULL AND NEW.effective_to IS NOT NULL
          AND (to_jsonb(NEW) - 'effective_to' - 'updated_at') = (to_jsonb(OLD) - 'effective_to' - 'updated_at') THEN
          RETURN NEW;
        END IF;
        RAISE EXCEPTION 'guam_ccpwr_schedules are append-only; add a new version instead'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      DROP TRIGGER IF EXISTS guam_ccpwr_schedules_append_only ON #{CCPWR_TABLE};
      CREATE TRIGGER guam_ccpwr_schedules_append_only
        BEFORE UPDATE OR DELETE ON #{CCPWR_TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{CCPWR_TRIGGER_FUNCTION_NAME}();

      DROP TRIGGER IF EXISTS guam_ccpwr_schedules_no_truncate ON #{CCPWR_TABLE};
      CREATE TRIGGER guam_ccpwr_schedules_no_truncate
        BEFORE TRUNCATE ON #{CCPWR_TABLE}
        FOR EACH STATEMENT EXECUTE FUNCTION #{CCPWR_TRIGGER_FUNCTION_NAME}();

      REVOKE ALL ON TABLE #{target}.#{CCPWR_TABLE} FROM PUBLIC;

      DO $guam_ccpwr_schedules_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE #{target}.#{CCPWR_TABLE} FROM payroll_app;
          GRANT SELECT ON TABLE #{target}.#{CCPWR_TABLE} TO payroll_app;
        END IF;
      END;
      $guam_ccpwr_schedules_grants$;
    SQL
  end

  def self.drop_ccpwr_sql
    <<~SQL
      DROP FUNCTION IF EXISTS #{CCPWR_TRIGGER_FUNCTION_NAME}();
    SQL
  end
end
