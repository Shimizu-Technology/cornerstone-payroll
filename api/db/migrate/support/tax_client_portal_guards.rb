# frozen_string_literal: true

require "pg"

# Database guards for cross-org Tax Client Portal account links and single-use
# invite redemption (#983).
#
# - tax_client_account_links_organization_pinned (BEFORE UPDATE OF
#   organization_id): reuses refuse_tax_organization_change so a portal link
#   never moves to another organization, even in the Tax system scope.
# - tax_portal_links_for_user(p_user_id bigint): narrow STABLE SECURITY DEFINER
#   cross-org lookup of active portal links for an active user in active
#   organizations with org.tax_practice.client_portal switched on. Returns only
#   link and organization routing metadata — zero taxpayer PII — so /api/v1/auth/me,
#   ClerkAuthenticatable portal origin checks, and TaxPortal::BaseController can
#   resolve portal workspaces cleanly before entering TenantScope.with_tax_portal.
#   Non-self links with authorization_basis = 'sec_7216_disclosure_consent' are
#   returned only while their referenced portal_third_party_access Disclosure
#   consent remains unrevoked and unexpired.
# - tax_portal_invite_by_digest(p_token_digest text): narrow STABLE SECURITY
#   DEFINER lookup of a single unexpired, unredeemed invited link by its SHA-256
#   token digest, callable only before any tenant scope or in the Tax system
#   scope.
module TaxClientPortalGuards
  TABLE = "tax_client_account_links"
  TABLES = [ TABLE ].freeze

  LINKS_FOR_USER_NAME = "tax_portal_links_for_user"
  LINKS_FOR_USER_SIGNATURE = "#{LINKS_FOR_USER_NAME}(bigint)".freeze
  INVITE_BY_DIGEST_NAME = "tax_portal_invite_by_digest"
  INVITE_BY_DIGEST_SIGNATURE = "#{INVITE_BY_DIGEST_NAME}(text)".freeze

  FUNCTION_ATTRIBUTES = {
    security_definer: true,
    config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ]
  }.freeze

  CLIENT_PORTAL_SWITCH_KEY = "org.tax_practice.client_portal"
  NON_SELF_DIRECT_BASES = %w[joint_return_spouse form_2848_poa form_8821 entity_officer].freeze

  def self.organization_trigger_name(table = TABLE)
    "#{table}_organization_pinned"
  end

  def self.schema_sql(schema)
    [
      trigger_sql,
      table_grants_sql(schema),
      links_for_user_sql(schema),
      invite_by_digest_sql(schema)
    ].join("\n")
  end

  def self.table_grants_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      DO $tax_client_account_links_table_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE DELETE ON TABLE #{target}.#{TABLE} FROM payroll_app;
        END IF;
      END;
      $tax_client_account_links_table_grants$;
    SQL
  end

  def self.trigger_sql
    <<~SQL
      CREATE OR REPLACE TRIGGER #{organization_trigger_name}
        BEFORE UPDATE OF organization_id ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();
    SQL
  end

  def self.links_for_user_sql(schema)
    target = PG::Connection.quote_ident(schema)
    signature = "#{target}.#{LINKS_FOR_USER_SIGNATURE}"
    direct_bases = NON_SELF_DIRECT_BASES.map { |basis| "'#{basis}'" }.join(", ")
    <<~SQL
      CREATE OR REPLACE FUNCTION #{LINKS_FOR_USER_NAME}(p_user_id bigint)
      RETURNS TABLE (
        id bigint,
        organization_id bigint,
        organization_name text,
        portal_host_label text,
        tax_client_id bigint,
        user_id bigint,
        relationship text,
        authorization_basis text,
        notification_preference text,
        accepted_at timestamptz
      )
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT
          l.id,
          l.organization_id,
          o.name::text AS organization_name,
          o.portal_host_label::text AS portal_host_label,
          l.tax_client_id,
          l.user_id,
          l.relationship::text AS relationship,
          l.authorization_basis::text AS authorization_basis,
          l.notification_preference::text AS notification_preference,
          l.accepted_at
        FROM #{target}.#{TABLE} l
        JOIN #{target}.users u ON u.id = l.user_id AND u.active
        JOIN #{target}.organizations o ON o.id = l.organization_id AND o.status = 'active'
        JOIN #{target}.tax_clients tc
          ON tc.id = l.tax_client_id
         AND tc.organization_id = l.organization_id
         AND tc.archived_at IS NULL
         AND tc.system_kind IS NULL
        WHERE p_user_id IS NOT NULL
          AND l.user_id = p_user_id
          AND l.status = 'active'
          AND l.revoked_at IS NULL
          AND EXISTS (
            SELECT 1 FROM #{target}.organization_module_switches s
            WHERE s.organization_id = o.id
              AND s.key = '#{CLIENT_PORTAL_SWITCH_KEY}'
              AND s.turned_off_at IS NULL
          )
          AND (
            l.relationship = 'self'
            OR l.authorization_basis IN (#{direct_bases})
            OR (
              l.authorization_basis = 'sec_7216_disclosure_consent'
              AND EXISTS (
                SELECT 1 FROM #{target}.tax_return_consents c
                WHERE c.id = l.tax_return_consent_id
                  AND c.organization_id = l.organization_id
                  AND c.tax_client_id = l.tax_client_id
                  AND c.consent_kind = 'disclosure'
                  AND c.purpose_key = 'portal_third_party_access'
                  AND c.revoked_at IS NULL
                  AND c.expires_at > clock_timestamp()
              )
            )
          )
          AND #{links_for_user_scope_predicate(target)}
        ORDER BY CASE WHEN l.relationship = 'self' THEN 0 ELSE 1 END, l.organization_id, l.id
      $$;

      #{grant_sql(signature, LINKS_FOR_USER_NAME)}
    SQL
  end

  def self.invite_by_digest_sql(schema)
    target = PG::Connection.quote_ident(schema)
    signature = "#{target}.#{INVITE_BY_DIGEST_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{INVITE_BY_DIGEST_NAME}(p_token_digest text)
      RETURNS TABLE (
        id bigint,
        organization_id bigint,
        organization_name text,
        portal_host_label text,
        tax_client_id bigint,
        relationship text,
        authorization_basis text,
        tax_return_consent_id bigint,
        authority_document_id bigint,
        invited_email text,
        invite_expires_at timestamptz,
        notification_preference text
      )
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT
          l.id,
          l.organization_id,
          o.name::text AS organization_name,
          o.portal_host_label::text AS portal_host_label,
          l.tax_client_id,
          l.relationship::text AS relationship,
          l.authorization_basis::text AS authorization_basis,
          l.tax_return_consent_id,
          l.authority_document_id,
          l.invited_email::text AS invited_email,
          l.invite_expires_at,
          l.notification_preference::text AS notification_preference
        FROM #{target}.#{TABLE} l
        JOIN #{target}.organizations o ON o.id = l.organization_id AND o.status = 'active'
        JOIN #{target}.tax_clients tc
          ON tc.id = l.tax_client_id
         AND tc.organization_id = l.organization_id
         AND tc.archived_at IS NULL
         AND tc.system_kind IS NULL
        WHERE p_token_digest IS NOT NULL
          AND p_token_digest ~ '^[0-9a-f]{64}$'
          AND l.invite_token_digest = p_token_digest
          AND l.status = 'invited'
          AND l.user_id IS NULL
          AND l.revoked_at IS NULL
          AND l.invite_expires_at IS NOT NULL
          AND l.invite_expires_at > clock_timestamp()
          AND #{invite_by_digest_scope_predicate(target)}
        LIMIT 1
      $$;

      #{grant_sql(signature, INVITE_BY_DIGEST_NAME)}
    SQL
  end

  def self.links_for_user_scope_predicate(target)
    rls_mode = "coalesce(current_setting('app.rls_mode', true), '')"
    <<~SQL.squish
      (
        #{target}.app_try_company_id() IS NULL
        AND #{target}.app_try_website_scope() IS NULL
        AND #{target}.app_try_website_org_scope() IS NULL
        AND #{target}.app_try_website_company_scope() IS NULL
        AND #{target}.app_try_website_public_site_id() IS NULL
        AND (
          (#{rls_mode} IN ('', 'system') AND #{target}.app_try_tax_scope() IS NULL)
          OR (#{rls_mode} = 'tax_system' AND #{target}.app_try_tax_scope() = 'system')
          OR (
            #{target}.app_try_tax_scope() = 'portal'
            AND l.organization_id = #{target}.app_try_organization_id()
            AND l.tax_client_id = #{target}.app_try_tax_client_id()
          )
        )
      )
    SQL
  end
  private_class_method :links_for_user_scope_predicate

  def self.invite_by_digest_scope_predicate(target)
    rls_mode = "coalesce(current_setting('app.rls_mode', true), '')"
    <<~SQL.squish
      (
        (#{rls_mode} = 'tax_system' AND #{target}.app_try_tax_scope() = 'system')
        OR (
          #{rls_mode} = ''
          AND #{target}.app_try_organization_id() IS NULL
          AND #{target}.app_try_company_id() IS NULL
          AND #{target}.app_try_tax_scope() IS NULL
          AND #{target}.app_try_website_scope() IS NULL
          AND #{target}.app_try_website_org_scope() IS NULL
          AND #{target}.app_try_website_company_scope() IS NULL
          AND #{target}.app_try_website_public_site_id() IS NULL
        )
      )
    SQL
  end
  private_class_method :invite_by_digest_scope_predicate

  def self.grant_sql(signature, name)
    <<~SQL
      REVOKE ALL ON FUNCTION #{signature} FROM PUBLIC;

      DO $#{name}_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{signature} TO payroll_app;
        END IF;
      END;
      $#{name}_grants$;
    SQL
  end
  private_class_method :grant_sql

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP FUNCTION IF EXISTS #{target}.#{INVITE_BY_DIGEST_SIGNATURE};",
      "DROP FUNCTION IF EXISTS #{target}.#{LINKS_FOR_USER_SIGNATURE};",
      "DROP TRIGGER IF EXISTS #{organization_trigger_name} ON #{target}.#{TABLE};"
    ].join("\n")
  end
end
