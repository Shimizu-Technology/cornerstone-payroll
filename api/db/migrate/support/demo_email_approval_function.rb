# frozen_string_literal: true

require "pg"

# A narrow, RLS-safe answer to "is this address on this demo company's
# app-managed demo list?" (Settings → Demo access).
#
# A demo login is checked on every request, often inside another company's
# tenant scope (a demo client's home company differs from the client it has
# selected), and TenantScope deliberately refuses a nested scope. This
# SECURITY DEFINER function runs as its owner (the migration role, which
# bypasses RLS) and returns only a boolean for the exact company and address
# it's given: never rows, ids, or who added them. The runtime role may only
# EXECUTE it. Inside a company scope it answers only about demos in that
# company's organization, so a tenant session can't probe another firm's
# list; outside any scope (sign-in checks) and in system mode it answers for
# any demo.
#
# Same safety shape as LoginEligibleLinkFunction: row_security = off so a
# lost BYPASSRLS raises instead of silently filtering, search_path pinned,
# and every reference qualified to the installed schema. Only a demo company
# can answer true, so a stray row can never open a live company.
module DemoEmailApprovalFunction
  NAME = "payroll_demo_email_approved"
  ARGUMENTS = "(bigint, text)"
  SIGNATURE = "#{NAME}#{ARGUMENTS}".freeze

  def self.qualified_signature(schema)
    "#{PG::Connection.quote_ident(schema)}.#{SIGNATURE}"
  end

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{NAME}(p_company_id bigint, p_email text)
      RETURNS boolean
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT p_company_id IS NOT NULL AND nullif(btrim(p_email), '') IS NOT NULL
          AND EXISTS (
            SELECT 1 FROM #{target}.demo_email_approvals a
            JOIN #{target}.companies c ON c.id = a.company_id
            WHERE a.company_id = p_company_id
              AND a.email = lower(btrim(p_email))
              AND (c.demo = TRUE OR (c.payroll_environment = 'migration_rehearsal' AND c.test_workspace_purpose = 'demo'))
              AND (
                current_setting('app.rls_mode', true) = 'system'
                OR nullif(current_setting('app.current_company_id', true), '') IS NULL
                OR c.organization_id = (
                  SELECT scoped.organization_id FROM #{target}.companies scoped
                  WHERE scoped.id = nullif(current_setting('app.current_company_id', true), '')::bigint
                )
              )
          )
      $$;
      REVOKE ALL ON FUNCTION #{qualified_signature(schema)} FROM PUBLIC;
      DO $grant$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{qualified_signature(schema)} TO payroll_app;
        END IF;
      END;
      $grant$;
    SQL
  end
end
