# frozen_string_literal: true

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
module CertifiedPayrollGuards
  TABLE = "certified_payroll_rule_sets"
  TRIGGER_FUNCTION_NAME = "protect_certified_payroll_rule_sets"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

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
end
