# frozen_string_literal: true

require "pg"

# Database-level guard on `companies.organization_id` (issue #950, follow-up to
# the #949 review of WISP addendum G-8).
#
# Since #949, `rehome_company_audit_logs(bigint, bigint, bigint)` performs the
# company move itself and appends an immutable `audit_logs#rehomed` trace row.
# This guard closes the remaining paths: `payroll_app` running system-mode SQL
# could still `UPDATE companies SET organization_id = ...` directly, or DELETE a
# company and INSERT it again with the same id under another organization, and
# leave no trace either way.
#
# `companies_organization_move_guard` (BEFORE UPDATE, FOR EACH ROW, WHEN the
# value actually changes) refuses with SQLSTATE 42501 unless `current_user`
# holds the `companies` owner role. That admits exactly:
# - the schema owner and migrations (current_user is the owner), and
# - the SECURITY DEFINER rehome function, which runs as its owner (the
#   migration owner) even when called by `payroll_app`.
# `payroll_app` (or an owner session after `SET ROLE payroll_app`) is refused,
# whatever `app.rls_mode` says. Unlike the audit_logs escape hatch, there is no
# GUC to set: a GUC is forgeable by `payroll_app`, while `current_user` can only
# become the owner through an owner-owned SECURITY DEFINER function. The guard
# function itself must stay SECURITY INVOKER (a definer guard would always see
# the owner) with a pinned search_path; DatabaseIntegrity and
# RlsDatabase.company_move_guard_ready? both check that.
#
# No `UPDATE OF organization_id` column list: the WHEN predicate also catches a
# change made to NEW by an earlier BEFORE trigger, which a column list would miss.
#
# `payroll_app` loses DELETE on `companies`, which closes delete-and-reinsert.
# No runtime path deletes a company (there is no destroy action, and
# Organization has `dependent: :restrict_with_error`); owner sessions still can.
#
# INSERT stays allowed: company creation must set organization_id. `companies`
# is RLS-exempt (RlsTables::RLS_EXEMPT_TABLES), so nothing in the database binds
# a new company to the caller's organization; the application layer does
# (controllers assign current_user.organization, and clones copy the source
# company's organization).
module CompanyOrganizationMoveGuard
  TRIGGER_NAME = "companies_organization_move_guard"
  FUNCTION_NAME = "protect_companies_organization_move"
  # Attributes DatabaseIntegrity checks beyond the function body.
  FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ].freeze }.freeze

  # The function and trigger use unqualified names, like the other guards, so
  # DatabaseIntegrity can parse and compare them; migrations and schema loads
  # run in the target schema.
  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_owner oid;
      BEGIN
        SELECT relowner INTO v_owner FROM pg_class WHERE oid = TG_RELID;
        IF COALESCE(pg_has_role(current_user, v_owner, 'USAGE'), false) THEN
          RETURN NEW;
        END IF;

        RAISE EXCEPTION 'companies.organization_id can only change through rehome_company_audit_logs(bigint, bigint, bigint)'
          USING ERRCODE = 'insufficient_privilege',
                HINT = 'Move a company with OrganizationCompanyTransfer, which calls the rehome function.';
      END;
      $$;

      REVOKE ALL ON FUNCTION #{target}.#{FUNCTION_NAME}() FROM PUBLIC;

      CREATE OR REPLACE TRIGGER #{TRIGGER_NAME}
        BEFORE UPDATE ON companies
        FOR EACH ROW
        WHEN ((old.organization_id IS DISTINCT FROM new.organization_id))
        EXECUTE FUNCTION #{FUNCTION_NAME}();

      DO $company_move_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE DELETE ON TABLE #{target}.companies FROM payroll_app;
        END IF;
      END;
      $company_move_grants$;
    SQL
  end

  # The guard admits the rehome function only while its owner holds the
  # `companies` owner role. Run by the migration so a mismatch fails the deploy
  # instead of the first organization transfer.
  def self.owner_check_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      DO $company_move_owner_check$
      DECLARE
        v_rehome_owner oid;
        v_companies_owner oid;
      BEGIN
        SELECT proowner INTO v_rehome_owner FROM pg_proc
        WHERE oid = to_regprocedure('#{target}.rehome_company_audit_logs(bigint, bigint, bigint)');
        SELECT relowner INTO v_companies_owner FROM pg_class WHERE oid = '#{target}.companies'::regclass;
        IF v_rehome_owner IS NOT NULL AND NOT pg_has_role(v_rehome_owner, v_companies_owner, 'USAGE') THEN
          RAISE EXCEPTION 'rehome_company_audit_logs is owned by %, which does not hold the companies owner role %',
            pg_get_userbyid(v_rehome_owner), pg_get_userbyid(v_companies_owner)
            USING HINT = 'Run migrations as the companies owner so the move guard admits the rehome function.';
        END IF;
      END;
      $company_move_owner_check$;
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      DROP TRIGGER IF EXISTS #{TRIGGER_NAME} ON #{target}.companies;
      DROP FUNCTION IF EXISTS #{target}.#{FUNCTION_NAME}();

      DO $restore_company_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app')
          AND has_table_privilege('payroll_app', '#{target}.companies', 'INSERT') THEN
          GRANT DELETE ON TABLE #{target}.companies TO payroll_app;
        END IF;
      END;
      $restore_company_grants$;
    SQL
  end
end
