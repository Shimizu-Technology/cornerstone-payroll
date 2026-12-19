-- Applied by RlsDatabase.install! as the schema owner.
CREATE OR REPLACE FUNCTION app_current_company_id() RETURNS bigint
LANGUAGE plpgsql STABLE AS $$
DECLARE
  cid text := nullif(current_setting('app.current_company_id', true), '');
BEGIN
  -- The planner may evaluate the STABLE expression ahead of a policy's OR.
  IF current_setting('app.rls_mode', true) = 'system' THEN
    RETURN NULL;
  END IF;
  IF cid IS NULL THEN
    RAISE EXCEPTION 'RLS context missing: set app.current_company_id or app.rls_mode=system'
      USING ERRCODE = '42501';
  END IF;
  RETURN cid::bigint;
END;
$$;

CREATE SCHEMA IF NOT EXISTS rls_admin;
REVOKE ALL ON SCHEMA rls_admin FROM PUBLIC;
CREATE TABLE IF NOT EXISTS rls_admin.rls_kill_switch (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  bypass_enabled boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
  reason text
);
INSERT INTO rls_admin.rls_kill_switch (singleton) VALUES (true) ON CONFLICT DO NOTHING;
REVOKE ALL ON rls_admin.rls_kill_switch FROM PUBLIC;

DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
    GRANT USAGE ON SCHEMA rls_admin TO payroll_app;
    REVOKE ALL ON rls_admin.rls_kill_switch FROM payroll_app;
    GRANT SELECT ON rls_admin.rls_kill_switch TO payroll_app;
    -- The cross-company login link decision (a migration-defined SECURITY
    -- DEFINER function) is the runtime role's only way to see other companies.
    IF to_regprocedure('payroll_employee_login_link_decision(bigint, bigint, bigint[])') IS NOT NULL THEN
      REVOKE ALL ON FUNCTION payroll_employee_login_link_decision(bigint, bigint, bigint[]) FROM PUBLIC;
      GRANT EXECUTE ON FUNCTION payroll_employee_login_link_decision(bigint, bigint, bigint[]) TO payroll_app;
    END IF;
    -- Settings → Demo access: a yes or no for one demo company and address.
    IF to_regprocedure('payroll_demo_email_approved(bigint, text)') IS NOT NULL THEN
      REVOKE ALL ON FUNCTION payroll_demo_email_approved(bigint, text) FROM PUBLIC;
      GRANT EXECUTE ON FUNCTION payroll_demo_email_approved(bigint, text) TO payroll_app;
    END IF;
    -- Demo organizations: a yes or no for one demo organization and address.
    IF to_regprocedure('payroll_demo_organization_email_approved(bigint, text)') IS NOT NULL THEN
      REVOKE ALL ON FUNCTION payroll_demo_organization_email_approved(bigint, text) FROM PUBLIC;
      GRANT EXECUTE ON FUNCTION payroll_demo_organization_email_approved(bigint, text) TO payroll_app;
    END IF;
    -- audit_logs is append-only for the runtime role (WISP addendum G-8).
    IF to_regclass('audit_logs') IS NOT NULL THEN
      REVOKE UPDATE, DELETE, TRUNCATE ON TABLE audit_logs FROM payroll_app;
    END IF;
    IF to_regprocedure('rehome_company_audit_logs(bigint, bigint, bigint)') IS NOT NULL THEN
      REVOKE ALL ON FUNCTION rehome_company_audit_logs(bigint, bigint, bigint) FROM PUBLIC;
      GRANT EXECUTE ON FUNCTION rehome_company_audit_logs(bigint, bigint, bigint) TO payroll_app;
    END IF;
    -- No delete-and-reinsert company moves (#950).
    IF to_regclass('companies') IS NOT NULL THEN
      REVOKE DELETE ON TABLE companies FROM payroll_app;
    END IF;
  END IF;
END;
$$;

-- The installer calls this temporary function for every registered protected
-- table. Shared reference rows have a distinct read policy. policy_schema
-- attaches the policies to a same-named table elsewhere (rls:enforce builds
-- the expected policies on pg_temp copies to compare definitions); the
-- predicate still names target_schema.
-- BEGIN install_company_policy
CREATE OR REPLACE FUNCTION pg_temp.install_company_policy(
  target_schema text, child_table text, parent_table text DEFAULT NULL, foreign_key text DEFAULT NULL, shared_read boolean DEFAULT false,
  policy_schema text DEFAULT NULL, org_scoped boolean DEFAULT false
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  condition text;
  company_function text := format('%I.app_current_company_id()', target_schema);
  target text := format('%I.%I', coalesce(policy_schema, target_schema), child_table);
BEGIN
  IF org_scoped THEN
    condition := format(
      'EXISTS (SELECT 1 FROM %I.companies AS org_company WHERE org_company.id = %s AND org_company.organization_id = %I.organization_id)',
      target_schema, company_function, child_table
    );
  ELSIF parent_table IS NULL THEN
    condition := format('company_id = %s', company_function);
  ELSE
    condition := format(
      'EXISTS (SELECT 1 FROM %I.%I AS parent WHERE parent.id = %I.%I AND parent.company_id = %s)',
      target_schema, parent_table, child_table, foreign_key, company_function
    );
  END IF;

  condition := format('current_setting(''app.rls_mode'', true) = ''system'' OR (%s)', condition);
  EXECUTE format('DROP POLICY IF EXISTS company_isolation ON %s', target);
  EXECUTE format('DROP POLICY IF EXISTS company_select ON %s', target);
  EXECUTE format('DROP POLICY IF EXISTS company_insert ON %s', target);
  EXECUTE format('DROP POLICY IF EXISTS company_update ON %s', target);
  EXECUTE format('DROP POLICY IF EXISTS company_delete ON %s', target);

  IF child_table = 'employee_tax_id_history' AND EXISTS (
    SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass(target) AND attname = 'w9_tin_key' AND NOT attisdropped
  ) THEN
    EXECUTE format(
      'CREATE POLICY company_select ON %s FOR SELECT USING ((%s) AND
        ((w9_tin_key IS NULL AND current_setting(''app.tax_id_history_access'', true) = ''agency_copy'') OR
         (w9_tin_key IS NOT NULL AND current_setting(''app.tax_id_history_access'', true) IN (''w9_agency_copy'', ''w9_apply''))))',
      target, condition
    );
    EXECUTE format(
      'CREATE POLICY company_insert ON %s FOR INSERT WITH CHECK ((%s) AND
        ((w9_tin_key IS NULL AND current_setting(''app.tax_id_history_access'', true) = ''replace'') OR
         (w9_tin_key IS NOT NULL AND current_setting(''app.tax_id_history_access'', true) = ''w9_capture'')))',
      target, condition
    );
  ELSIF child_table = 'employee_tax_id_history' THEN
    -- The runtime role must opt in twice: a tenant scope and an explicit,
    -- transaction-local read (agency copy) or write (identifier replacement).
    -- There are no runtime update or delete policies.
    EXECUTE format(
      'CREATE POLICY company_select ON %s FOR SELECT USING ((%s) AND current_setting(''app.tax_id_history_access'', true) = ''agency_copy'')',
      target, condition
    );
    EXECUTE format(
      'CREATE POLICY company_insert ON %s FOR INSERT WITH CHECK ((%s) AND current_setting(''app.tax_id_history_access'', true) = ''replace'')',
      target, condition
    );
  ELSIF shared_read THEN
    EXECUTE format(
      'CREATE POLICY company_select ON %s FOR SELECT USING (company_id IS NULL OR (%s))',
      target, condition
    );
    EXECUTE format('CREATE POLICY company_insert ON %s FOR INSERT WITH CHECK (%s)', target, condition);
    EXECUTE format('CREATE POLICY company_update ON %s FOR UPDATE USING (%s) WITH CHECK (%s)', target, condition, condition);
    EXECUTE format('CREATE POLICY company_delete ON %s FOR DELETE USING (%s)', target, condition);
  ELSE
    EXECUTE format(
      'CREATE POLICY company_isolation ON %s USING (%s) WITH CHECK (%s)',
      target, condition, condition
    );
  END IF;
END;
$$;
-- END install_company_policy
