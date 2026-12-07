# frozen_string_literal: true

require "pg"

# Runtime functions for the isolated Tax Practice and Website RLS classes
# (#968). These never touch a Payroll table policy.
#
# - Non-raising STABLE GUC readers. Payroll's app_current_company_id() raises
#   42501 when the company is unset; Tax and Website policies must instead
#   see NULL and match nothing. Values that aren't well formed also read as
#   NULL, so a reader can never raise inside a policy.
# - organization_module_runtime_state(bigint): a narrow SECURITY DEFINER
#   resolver that returns only an organization's open switch keys, entitled
#   module keys, enforcement mode and custom domain limit. Tax and Website
#   organization scopes never set app.current_company_id, so they can't read
#   the RLS_ORG_PROTECTED_TABLES rows themselves, and must not nest
#   TenantScope.as_system to do so.
module IsolatedTaxRlsRuntimeFunctions
  BIGINT_PATTERN = "^[1-9][0-9]{0,17}$"
  UUID_PATTERN = "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"

  # name => [GUC, return type]
  GUC_READERS = {
    "app_try_company_id" => [ "app.current_company_id", "bigint" ],
    "app_try_organization_id" => [ "app.current_organization_id", "bigint" ],
    "app_try_tax_scope" => [ "app.tax_scope", "text" ],
    "app_try_tax_client_id" => [ "app.tax_client_id", "bigint" ],
    "app_try_tax_intake_submission_id" => [ "app.tax_intake_submission_id", "uuid" ],
    "app_try_website_scope" => [ "app.website_scope", "text" ],
    "app_try_website_org_scope" => [ "app.website_org_scope", "text" ],
    "app_try_website_company_scope" => [ "app.website_company_scope", "text" ],
    "app_try_website_public_site_id" => [ "app.website_public_site_id", "bigint" ]
  }.freeze

  RUNTIME_STATE_NAME = "organization_module_runtime_state"
  RUNTIME_STATE_SIGNATURE = "#{RUNTIME_STATE_NAME}(bigint)".freeze
  RUNTIME_STATE_ATTRIBUTES = {
    security_definer: true, config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ]
  }.freeze

  def self.schema_sql(schema)
    "#{guc_readers_sql}\n#{runtime_state_sql(schema)}"
  end

  def self.guc_readers_sql
    GUC_READERS.map do |name, (setting, type)|
      value = "pg_catalog.current_setting('#{setting}', true)"
      expression = case type
      when "text" then "NULLIF(#{value}, '')"
      when "bigint" then "CASE WHEN #{value} OPERATOR(pg_catalog.~) '#{BIGINT_PATTERN}' THEN #{value}::bigint END"
      when "uuid" then "CASE WHEN #{value} OPERATOR(pg_catalog.~) '#{UUID_PATTERN}' THEN #{value}::uuid END"
      end
      <<~SQL
        CREATE OR REPLACE FUNCTION #{name}() RETURNS #{type}
        LANGUAGE sql STABLE AS $$
          SELECT #{expression}
        $$;
      SQL
    end.join("\n")
  end

  def self.runtime_state_sql(schema)
    target = PG::Connection.quote_ident(schema)
    signature = "#{target}.#{RUNTIME_STATE_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{RUNTIME_STATE_NAME}(p_organization_id bigint)
      RETURNS TABLE (active_switch_keys text[], entitled_module_keys text[], enforcement_mode text, custom_domain_limit integer)
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT
          coalesce((
            SELECT array_agg(DISTINCT s.key::text ORDER BY s.key::text)
            FROM #{target}.organization_module_switches s
            WHERE s.organization_id = o.id AND s.turned_off_at IS NULL
          ), ARRAY[]::text[]),
          coalesce((
            SELECT array_agg(DISTINCT k.value ORDER BY k.value)
            FROM jsonb_array_elements_text(
              CASE WHEN jsonb_typeof(e.enabled_module_keys) = 'array' THEN e.enabled_module_keys ELSE '[]'::jsonb END
            ) AS k(value)
          ), ARRAY[]::text[]),
          coalesce(e.enforcement_mode::text, 'advisory'),
          CASE WHEN (e.limits ->> 'custom_domain_limit') ~ '^[0-9]{1,9}$'
            THEN (e.limits ->> 'custom_domain_limit')::integer END
        FROM #{target}.organizations o
        LEFT JOIN #{target}.organization_entitlements e
          ON e.organization_id = o.id AND e.superseded_at IS NULL
        WHERE p_organization_id IS NOT NULL AND o.id = p_organization_id
      $$;

      REVOKE ALL ON FUNCTION #{signature} FROM PUBLIC;

      DO $isolated_runtime_state_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{signature} TO payroll_app;
        END IF;
      END;
      $isolated_runtime_state_grants$;
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    readers = GUC_READERS.keys.map { |name| "DROP FUNCTION IF EXISTS #{target}.#{name}();" }
    ([ "DROP FUNCTION IF EXISTS #{target}.#{RUNTIME_STATE_SIGNATURE};" ] + readers).join("\n")
  end
end
