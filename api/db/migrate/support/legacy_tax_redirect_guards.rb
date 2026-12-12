# frozen_string_literal: true

require "pg"

# legacy_tax_redirect_lookup(p_hostname, p_entity_type, p_legacy_id) for the
# public legacy Tax URL redirector (p4.06, #998).
#
# A narrow STABLE SECURITY DEFINER resolver, granted only to payroll_app. It
# finds the firm's site through tenant_domain_resolve itself, so it answers
# only where that resolver does (a verified custom domain or a published
# <site_host_label>.sites.<base domain> host, an active organization, and
# publishing on), and only for the organization's own site (company_id IS
# NULL). It returns routing fields and nothing else:
#
# - organization_id;
# - portal_host_label, only while the firm's branded Tax Client Portal is
#   live (tenant_domain_resolve's tax_client_portal capability);
# - native_id, the Payroll row a legacy tax_client or tax_return ID became in
#   that organization's legacy_tax_id_mappings, or NULL.
#
# No taxpayer name, email or return data ever leaves it.
module LegacyTaxRedirectGuards
  LOOKUP_NAME = "legacy_tax_redirect_lookup"
  LOOKUP_SIGNATURE = "#{LOOKUP_NAME}(text, text, bigint)".freeze
  LOOKUP_ATTRIBUTES = {
    security_definer: true, config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ]
  }.freeze
  ENTITY_TYPES = %w[tax_client tax_return].freeze

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    signature = "#{target}.#{LOOKUP_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{LOOKUP_NAME}(p_hostname text, p_entity_type text, p_legacy_id bigint)
      RETURNS TABLE (organization_id bigint, portal_host_label text, native_id bigint)
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT
          r.organization_id,
          CASE WHEN 'tax_client_portal' = ANY (r.active_capabilities) THEN o.portal_host_label::text END,
          (
            SELECT m.native_id
            FROM #{target}.legacy_tax_id_mappings m
            WHERE p_entity_type IN (#{ENTITY_TYPES.map { |type| "'#{type}'" }.join(', ')})
              AND p_legacy_id > 0
              AND m.organization_id = r.organization_id
              AND m.entity_type = p_entity_type
              AND m.legacy_id = p_legacy_id
          )
        FROM #{target}.tenant_domain_resolve(p_hostname) r
        JOIN #{target}.organizations o ON o.id = r.organization_id
        WHERE r.company_id IS NULL
        LIMIT 1
      $$;

      REVOKE ALL ON FUNCTION #{signature} FROM PUBLIC;

      DO $legacy_tax_redirect_lookup_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{signature} TO payroll_app;
        END IF;
      END;
      $legacy_tax_redirect_lookup_grants$;
    SQL
  end

  def self.drop_sql(schema)
    "DROP FUNCTION IF EXISTS #{PG::Connection.quote_ident(schema)}.#{LOOKUP_SIGNATURE};"
  end
end
