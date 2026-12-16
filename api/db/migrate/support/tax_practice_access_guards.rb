# frozen_string_literal: true

require "pg"

# Database guards for demo organizations and Tax staff access (#970).
#
# - organizations_demo_immutable (BEFORE UPDATE): organizations.demo is set
#   only when the organization is created. Any later change, on or off, raises,
#   whoever runs it.
# - tax_staff_grant_lookup(user_id, organization_id): a narrow STABLE SECURITY
#   DEFINER read of one active Tax staff grant. Tax Practice requests call it
#   uncached before entering TenantScope.with_tax_staff, where the Payroll
#   organization policy on tax_staff_access_grants matches nothing. It answers
#   only for an active staff login of that organization (never an employee,
#   client or employee-app identity), and inside a tenant scope
#   only for that scope's own organization, like
#   organization_module_runtime_state.
module TaxPracticeAccessGuards
  DEMO_TRIGGER_FUNCTION_NAME = "protect_organization_demo_flag"
  DEMO_TRIGGER_FUNCTION_SIGNATURE = "#{DEMO_TRIGGER_FUNCTION_NAME}()".freeze
  DEMO_TRIGGER_NAME = "organizations_demo_immutable"
  DEMO_TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  GRANT_LOOKUP_NAME = "tax_staff_grant_lookup"
  GRANT_LOOKUP_SIGNATURE = "#{GRANT_LOOKUP_NAME}(bigint, bigint)".freeze
  GRANT_LOOKUP_ATTRIBUTES = {
    security_definer: true, config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ]
  }.freeze
  SYSTEM_RLS_MODES = %w[system tax_system website_system].freeze
  # users.role values (User.roles) that never hold Tax staff access:
  # employee, client, portal_employee, time_supervisor and tax_client.
  INELIGIBLE_ROLE_VALUES = [ 2, 4, 7, 9, 10 ].freeze
  PREVIOUS_INELIGIBLE_ROLE_VALUES = [ 2, 4, 7 ].freeze

  def self.schema_sql(schema)
    "#{demo_guard_sql}\n#{grant_lookup_sql(schema)}"
  end

  def self.demo_guard_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION #{DEMO_TRIGGER_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF OLD.demo IS DISTINCT FROM NEW.demo THEN
          RAISE EXCEPTION 'organizations.demo is set at creation and cannot be changed'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{DEMO_TRIGGER_NAME}
        BEFORE UPDATE ON organizations
        FOR EACH ROW EXECUTE FUNCTION #{DEMO_TRIGGER_FUNCTION_NAME}();
    SQL
  end

  def self.grant_lookup_sql(schema, ineligible_role_values: INELIGIBLE_ROLE_VALUES)
    target = PG::Connection.quote_ident(schema)
    signature = "#{target}.#{GRANT_LOOKUP_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{GRANT_LOOKUP_NAME}(p_user_id bigint, p_organization_id bigint)
      RETURNS TABLE (id bigint, organization_id bigint, user_id bigint, tax_role text, status text)
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT g.id, g.organization_id, g.user_id, g.tax_role::text, g.status::text
        FROM #{target}.tax_staff_access_grants g
        JOIN #{target}.users u ON u.id = g.user_id AND u.organization_id = g.organization_id AND u.active
          AND u.role NOT IN (#{ineligible_role_values.join(', ')})
        WHERE p_user_id IS NOT NULL AND p_organization_id IS NOT NULL
          AND g.user_id = p_user_id AND g.organization_id = p_organization_id
          AND g.status = 'active' AND g.revoked_at IS NULL
          AND (
            coalesce(current_setting('app.rls_mode', true), '') IN (#{SYSTEM_RLS_MODES.map { |mode| "'#{mode}'" }.join(', ')})
            OR (
              coalesce(#{target}.app_try_organization_id(), g.organization_id) = g.organization_id
              AND (
                #{target}.app_try_company_id() IS NULL
                OR EXISTS (
                  SELECT 1 FROM #{target}.companies c
                  WHERE c.id = #{target}.app_try_company_id() AND c.organization_id = g.organization_id
                )
              )
            )
          )
        ORDER BY g.id
        LIMIT 1
      $$;

      REVOKE ALL ON FUNCTION #{signature} FROM PUBLIC;

      DO $tax_staff_grant_lookup_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{signature} TO payroll_app;
        END IF;
      END;
      $tax_staff_grant_lookup_grants$;
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      DROP FUNCTION IF EXISTS #{target}.#{GRANT_LOOKUP_SIGNATURE};
      DROP TRIGGER IF EXISTS #{DEMO_TRIGGER_NAME} ON #{target}.organizations;
      DROP FUNCTION IF EXISTS #{target}.#{DEMO_TRIGGER_FUNCTION_SIGNATURE};
    SQL
  end
end
