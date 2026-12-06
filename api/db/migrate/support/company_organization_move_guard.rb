# frozen_string_literal: true

require "pg"

# Database-level guard on `companies.organization_id` (issue #950, follow-up to
# the #949 review of WISP addendum G-8).
#
# Since #949, `rehome_company_audit_logs(bigint, bigint, bigint)` performs the
# company move itself and appends an immutable `audit_logs#rehomed` trace row.
# This guard closes the remaining path: `payroll_app` running system-mode SQL
# could still `UPDATE companies SET organization_id = ...` directly and leave no
# trace.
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
# become the owner through an owner-owned SECURITY DEFINER function.
#
# No `UPDATE OF organization_id` column list: the WHEN predicate also catches a
# change made to NEW by an earlier BEFORE trigger, which a column list would miss.
# INSERT stays allowed; company creation sets organization_id and tenant-mode RLS
# WITH CHECK policies already bind it to the caller's organization.
module CompanyOrganizationMoveGuard
  TRIGGER_NAME = "companies_organization_move_guard"
  FUNCTION_NAME = "protect_companies_organization_move"

  # Unqualified names match the other guards so DatabaseIntegrity can parse and
  # compare the function body; migrations and schema loads run in the target schema.
  def self.schema_sql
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

      CREATE OR REPLACE TRIGGER #{TRIGGER_NAME}
        BEFORE UPDATE ON companies
        FOR EACH ROW
        WHEN ((old.organization_id IS DISTINCT FROM new.organization_id))
        EXECUTE FUNCTION #{FUNCTION_NAME}();
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      DROP TRIGGER IF EXISTS #{TRIGGER_NAME} ON #{target}.companies;
      DROP FUNCTION IF EXISTS #{target}.#{FUNCTION_NAME}();
    SQL
  end
end
