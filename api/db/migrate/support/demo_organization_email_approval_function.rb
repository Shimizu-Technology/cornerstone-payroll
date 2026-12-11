# frozen_string_literal: true

require "pg"

# A narrow, RLS-safe answer to "is this address on this demo organization's
# app-managed demo list?" (DemoAccess.authorize_organization_invite!).
#
# Mirrors DemoEmailApprovalFunction for immutable demo organizations
# (organizations.demo = TRUE). Runs as its owner (the migration role, which
# bypasses RLS) and returns only a boolean for the exact organization and
# address it is given: never rows, ids, or who added them. Inside a Payroll
# company scope or a Tax Practice organization scope it answers only about
# that scope's own organization; outside any scope (sign-in checks, jobs) and
# in system mode it answers for any demo organization.
module DemoOrganizationEmailApprovalFunction
  NAME = "payroll_demo_organization_email_approved"
  ARGUMENTS = "(bigint, text)"
  SIGNATURE = "#{NAME}#{ARGUMENTS}".freeze
  FUNCTION_ATTRIBUTES = {
    security_definer: true,
    config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ].freeze
  }.freeze

  def self.qualified_signature(schema)
    "#{PG::Connection.quote_ident(schema)}.#{SIGNATURE}"
  end

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{NAME}(p_organization_id bigint, p_email text)
      RETURNS boolean
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT p_organization_id IS NOT NULL AND nullif(btrim(p_email), '') IS NOT NULL
          AND EXISTS (
            SELECT 1 FROM #{target}.demo_organization_email_approvals a
            JOIN #{target}.organizations o ON o.id = a.organization_id
            WHERE a.organization_id = p_organization_id
              AND a.email = lower(btrim(p_email))
              AND o.demo = TRUE
              AND (
                current_setting('app.rls_mode', true) = 'system'
                OR (
                  current_setting('app.rls_mode', true) = 'tax_system'
                  AND current_setting('app.tax_scope', true) = 'system'
                )
                OR (
                  nullif(current_setting('app.current_company_id', true), '') IS NULL
                  AND nullif(current_setting('app.current_organization_id', true), '') IS NULL
                  AND nullif(current_setting('app.tax_scope', true), '') IS NULL
                  AND nullif(current_setting('app.website_scope', true), '') IS NULL
                  AND nullif(current_setting('app.rls_mode', true), '') IS NULL
                )
                OR (
                  nullif(current_setting('app.current_company_id', true), '') IS NOT NULL
                  AND o.id = (
                    SELECT scoped.organization_id FROM #{target}.companies scoped
                    WHERE scoped.id = nullif(current_setting('app.current_company_id', true), '')::bigint
                  )
                )
                OR (
                  nullif(current_setting('app.current_organization_id', true), '') IS NOT NULL
                  AND o.id = nullif(current_setting('app.current_organization_id', true), '')::bigint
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
