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

  def self.project_schema_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_certified_payroll_projects()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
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

  def self.drop_project_sql
    PROJECT_TRIGGER_FUNCTION_NAMES.map { |name| "DROP FUNCTION IF EXISTS #{name}();" }.join("\n")
  end
end
