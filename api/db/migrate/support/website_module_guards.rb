# frozen_string_literal: true

require "pg"

# Database guards and SECURITY DEFINER runtime functions for the isolated
# Universal Website module (#986):
#
# 1. website_audit_logs append-only enforcement:
#    - PUBLIC holds nothing and payroll_app holds SELECT only. Every write goes
#      through website_audit_log_append.
#    - website_audit_logs_append_only (BEFORE UPDATE OR DELETE) and
#      website_audit_logs_no_truncate (BEFORE TRUNCATE) refuse every mutation
#      unless BOTH current_user and session_user hold the table owner role AND
#      app.website_audit_log_owner_escape_hatch = 'allow_owner_mutation'.
# 2. tenant_sites immutability trigger (tenant_sites_immutability_guard):
#    - organization_id and company_id never change after creation.
#    - first_published_at never clears once set.
#    - site_host_label is immutable once first_published_at IS NOT NULL.
# 3. website_audit_log_append(...): VOLATILE SECURITY DEFINER append-only writer
#    for website_audit_logs, granted only to payroll_app, scoped to Website
#    scopes or pre-scope denied/error events (never Tax scopes).
# 4. tenant_domain_resolve(p_hostname text): STABLE SECURITY DEFINER read-only
#    resolver across verified tenant_domains and published default platform
#    hosts (<site_host_label>.sites.<app.tenant_sites_base_domain>), returning
#    zero rows for unpublished sites, unverified domains, inactive orgs/companies,
#    practice copies, or closed publishing switches.
module WebsiteModuleGuards
  TABLES = %w[
    tenant_domains tenant_site_pages tenant_site_releases tenant_sites website_audit_logs website_form_submissions
  ].freeze

  AUDIT_TABLE = "website_audit_logs"
  AUDIT_TRIGGER_FUNCTION_NAME = "protect_website_audit_logs_append_only"
  AUDIT_TRIGGER_FUNCTION_SIGNATURE = "#{AUDIT_TRIGGER_FUNCTION_NAME}()".freeze
  # Trigger name => pg_trigger.tgtype (BEFORE UPDATE OR DELETE FOR EACH ROW;
  # BEFORE TRUNCATE FOR EACH STATEMENT).
  AUDIT_TRIGGERS = { "website_audit_logs_append_only" => 27, "website_audit_logs_no_truncate" => 34 }.freeze
  OWNER_ESCAPE_HATCH_GUC = "app.website_audit_log_owner_escape_hatch"
  OWNER_ESCAPE_HATCH_VALUE = "allow_owner_mutation"

  SITE_GUARD_FUNCTION_NAME = "protect_tenant_site_immutability"
  SITE_GUARD_FUNCTION_SIGNATURE = "#{SITE_GUARD_FUNCTION_NAME}()".freeze
  SITE_GUARD_TRIGGER_NAME = "tenant_sites_immutability_guard"

  APPEND_NAME = "website_audit_log_append"
  APPEND_PARAMETERS = [
    %w[p_organization_id bigint], %w[p_actor_type text], %w[p_event_category text], %w[p_action text],
    %w[p_outcome text], %w[p_company_id bigint], %w[p_actor_user_id bigint], %w[p_actor_label text],
    %w[p_reason text], %w[p_record_type text], %w[p_record_id text], %w[p_request_id text],
    %w[p_metadata jsonb]
  ].freeze
  REQUIRED_PARAMETERS = 5
  APPEND_SIGNATURE = "#{APPEND_NAME}(#{APPEND_PARAMETERS.map(&:last).join(', ')})".freeze

  WEBSITE_COMPANY_ID_READER_NAME = "app_try_website_company_id"
  WEBSITE_COMPANY_ID_READER_SIGNATURE = "#{WEBSITE_COMPANY_ID_READER_NAME}()".freeze
  BIGINT_PATTERN = "^[1-9][0-9]{0,17}$"

  DOMAIN_RESOLVE_NAME = "tenant_domain_resolve"
  DOMAIN_RESOLVE_SIGNATURE = "#{DOMAIN_RESOLVE_NAME}(text)".freeze

  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  SECURITY_DEFINER_ATTRIBUTES = {
    security_definer: true, config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ]
  }.freeze

  def self.guc_reader_sql
    value = "pg_catalog.current_setting('app.website_company_id', true)"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{WEBSITE_COMPANY_ID_READER_NAME}() RETURNS bigint
      LANGUAGE sql STABLE PARALLEL SAFE AS $$
        SELECT CASE WHEN #{value} OPERATOR(pg_catalog.~) '#{BIGINT_PATTERN}' THEN #{value}::bigint END
      $$;
    SQL
  end

  def self.schema_sql(schema)
    [
      guc_reader_sql,
      audit_triggers_and_grants_sql(schema),
      site_immutability_trigger_sql,
      append_function_sql(schema),
      domain_resolve_function_sql(schema)
    ].join("\n")
  end

  def self.audit_triggers_and_grants_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{AUDIT_TRIGGER_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_owner oid;
      BEGIN
        SELECT relowner INTO v_owner FROM pg_class WHERE oid = TG_RELID;

        IF COALESCE(pg_has_role(current_user, v_owner, 'USAGE'), false)
          AND COALESCE(pg_has_role(session_user, v_owner, 'USAGE'), false)
          AND COALESCE(current_setting('#{OWNER_ESCAPE_HATCH_GUC}', true), '') = '#{OWNER_ESCAPE_HATCH_VALUE}' THEN
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          ELSIF TG_OP = 'UPDATE' THEN
            RETURN NEW;
          ELSE
            RETURN NULL;
          END IF;
        END IF;

        RAISE EXCEPTION 'website_audit_logs are append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      CREATE OR REPLACE TRIGGER website_audit_logs_append_only
        BEFORE UPDATE OR DELETE ON website_audit_logs
        FOR EACH ROW EXECUTE FUNCTION #{AUDIT_TRIGGER_FUNCTION_NAME}();

      CREATE OR REPLACE TRIGGER website_audit_logs_no_truncate
        BEFORE TRUNCATE ON website_audit_logs
        FOR EACH STATEMENT EXECUTE FUNCTION #{AUDIT_TRIGGER_FUNCTION_NAME}();

      REVOKE ALL ON TABLE #{target}.#{AUDIT_TABLE} FROM PUBLIC;

      DO $website_audit_table_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE #{target}.#{AUDIT_TABLE} FROM payroll_app;
          GRANT SELECT ON TABLE #{target}.#{AUDIT_TABLE} TO payroll_app;
        END IF;
      END;
      $website_audit_table_grants$;
    SQL
  end

  def self.site_immutability_trigger_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION #{SITE_GUARD_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF OLD.organization_id IS DISTINCT FROM NEW.organization_id
          OR OLD.company_id IS DISTINCT FROM NEW.company_id THEN
          RAISE EXCEPTION 'tenant_sites scope (organization_id, company_id) cannot be changed'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.first_published_at IS NOT NULL AND NEW.first_published_at IS NULL THEN
          RAISE EXCEPTION 'tenant_sites.first_published_at cannot be cleared once set'
            USING ERRCODE = 'check_violation';
        END IF;

        IF OLD.first_published_at IS NOT NULL AND OLD.site_host_label IS DISTINCT FROM NEW.site_host_label THEN
          RAISE EXCEPTION 'tenant_sites.site_host_label is immutable once published'
            USING ERRCODE = 'check_violation';
        END IF;

        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{SITE_GUARD_TRIGGER_NAME}
        BEFORE UPDATE ON tenant_sites
        FOR EACH ROW EXECUTE FUNCTION #{SITE_GUARD_FUNCTION_NAME}();
    SQL
  end

  def self.append_function_sql(schema)
    target = PG::Connection.quote_ident(schema)
    parameters = APPEND_PARAMETERS.each_with_index.map do |(name, type), index|
      "  #{name} #{type}#{' DEFAULT NULL' if index >= REQUIRED_PARAMETERS}"
    end.join(",\n")
    <<~SQL
      CREATE OR REPLACE FUNCTION #{APPEND_NAME}(
      #{parameters}
      )
      RETURNS bigint
      LANGUAGE plpgsql
      VOLATILE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
      DECLARE
        v_rls_mode text := COALESCE(current_setting('app.rls_mode', true), '');
        v_website_scope text := #{target}.app_try_website_scope();
        v_website_org_scope text := #{target}.app_try_website_org_scope();
        v_website_company_scope text := #{target}.app_try_website_company_scope();
        v_public_site_id bigint := #{target}.app_try_website_public_site_id();
        v_scope_organization_id bigint := #{target}.app_try_organization_id();
        v_payroll_company_id bigint := #{target}.app_try_company_id();
        v_website_company_id bigint := #{target}.app_try_website_company_id();
        v_id bigint;
      BEGIN
        IF #{target}.app_try_tax_scope() IS NOT NULL OR #{target}.app_try_tax_client_id() IS NOT NULL
          OR #{target}.app_try_tax_intake_submission_id() IS NOT NULL THEN
          RAISE EXCEPTION 'website_audit_log_append never runs in a Tax scope'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF p_organization_id IS NULL THEN
          RAISE EXCEPTION 'website_audit_log_append requires p_organization_id'
            USING ERRCODE = 'check_violation';
        END IF;

        IF p_company_id IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM #{target}.companies c
          WHERE c.id = p_company_id AND c.organization_id = p_organization_id
        ) THEN
          RAISE EXCEPTION 'website_audit_log_append requires company to belong to p_organization_id'
            USING ERRCODE = 'check_violation';
        END IF;

        IF v_rls_mode = 'website_system' AND v_website_scope IS NOT DISTINCT FROM 'system' THEN
          NULL;
        ELSIF v_website_org_scope = 'true' THEN
          IF v_rls_mode <> '' OR v_payroll_company_id IS NOT NULL OR v_website_company_id IS NOT NULL
            OR v_scope_organization_id IS NULL
            OR p_organization_id IS DISTINCT FROM v_scope_organization_id OR p_company_id IS NOT NULL THEN
            RAISE EXCEPTION 'website_audit_log_append can only write the active Website organization scope'
              USING ERRCODE = 'insufficient_privilege';
          END IF;
        ELSIF v_website_company_scope = 'true' THEN
          IF v_rls_mode <> '' OR v_payroll_company_id IS NOT NULL
            OR v_scope_organization_id IS NULL OR v_website_company_id IS NULL
            OR p_organization_id IS DISTINCT FROM v_scope_organization_id
            OR p_company_id IS DISTINCT FROM v_website_company_id THEN
            RAISE EXCEPTION 'website_audit_log_append can only write the active Website company scope'
              USING ERRCODE = 'insufficient_privilege';
          END IF;
        ELSIF v_public_site_id IS NOT NULL THEN
          IF v_rls_mode <> '' OR v_payroll_company_id IS NOT NULL OR NOT EXISTS (
            SELECT 1 FROM #{target}.tenant_sites s
            WHERE s.id = v_public_site_id
              AND s.organization_id = p_organization_id
              AND s.company_id IS NOT DISTINCT FROM p_company_id
          ) THEN
            RAISE EXCEPTION 'website_audit_log_append can only write the active public site scope'
              USING ERRCODE = 'insufficient_privilege';
          END IF;
        -- Pre-scope denials/errors match tax_audit_log_append: callers before
        -- entering a Website scope may record denied/error events only.
        ELSIF v_rls_mode = '' AND v_scope_organization_id IS NULL AND v_payroll_company_id IS NULL
          AND v_website_company_id IS NULL AND v_website_scope IS NULL THEN
          IF p_outcome IS DISTINCT FROM 'denied' AND p_outcome IS DISTINCT FROM 'error' THEN
            RAISE EXCEPTION 'website_audit_log_append records only denied or error outcomes before any scope'
              USING ERRCODE = 'insufficient_privilege';
          END IF;
        ELSE
          RAISE EXCEPTION 'website_audit_log_append runs only in a Website scope or pre-scope denial'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        INSERT INTO #{target}.#{AUDIT_TABLE} (
          organization_id, company_id, actor_type, actor_user_id, actor_label, event_category,
          action, outcome, reason, record_type, record_id, request_id, metadata, created_at
        ) VALUES (
          p_organization_id, p_company_id, p_actor_type, p_actor_user_id, p_actor_label, p_event_category,
          p_action, p_outcome, p_reason, p_record_type, p_record_id, p_request_id,
          COALESCE(p_metadata, '{}'::jsonb), CURRENT_TIMESTAMP
        )
        RETURNING id INTO v_id;

        RETURN v_id;
      END;
      $$;

      REVOKE ALL ON FUNCTION #{target}.#{APPEND_SIGNATURE} FROM PUBLIC;

      DO $website_audit_append_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{target}.#{APPEND_SIGNATURE} TO payroll_app;
        END IF;
      END;
      $website_audit_append_grants$;
    SQL
  end

  def self.domain_resolve_function_sql(schema)
    target = PG::Connection.quote_ident(schema)
    signature = "#{target}.#{DOMAIN_RESOLVE_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{DOMAIN_RESOLVE_NAME}(p_hostname text)
      RETURNS TABLE (
        organization_id bigint,
        company_id bigint,
        tenant_site_id bigint,
        site_host_label text,
        template_key text,
        active_capabilities text[]
      )
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        WITH normalized AS (
          SELECT
            lower(rtrim(btrim(coalesce(p_hostname, '')), '.')) AS host,
            nullif(lower(rtrim(btrim(coalesce(current_setting('app.tenant_sites_base_domain', true), '')), '.')), '') AS base_domain
        ),
        matched_site AS (
          SELECT s.*
          FROM normalized n
          JOIN #{target}.tenant_domains d
            ON n.host <> '' AND lower(d.hostname) = n.host AND d.dns_status = 'verified'
          JOIN #{target}.tenant_sites s
            ON s.id = d.tenant_site_id
           AND s.organization_id = d.organization_id
           AND s.company_scope_id = d.company_scope_id
          UNION ALL
          SELECT s.*
          FROM normalized n
          JOIN #{target}.tenant_sites s
            ON n.host <> ''
           AND n.base_domain IS NOT NULL
           AND n.base_domain ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$'
           AND n.host = lower(s.site_host_label) || '.sites.' || n.base_domain
        )
        SELECT
          s.organization_id,
          s.company_id,
          s.id AS tenant_site_id,
          s.site_host_label::text,
          s.template_key::text,
          array_remove(ARRAY[
            'website',
            'public_forms',
            CASE WHEN s.company_id IS NULL AND EXISTS (
              SELECT 1 FROM #{target}.organization_module_switches oms_intake
              WHERE oms_intake.organization_id = o.id
                AND oms_intake.key = 'org.tax_practice.public_intake'
                AND oms_intake.turned_off_at IS NULL
            ) THEN 'tax_public_intake' END,
            CASE WHEN s.company_id IS NULL AND o.portal_host_label IS NOT NULL AND EXISTS (
              SELECT 1 FROM #{target}.organization_module_switches oms_portal
              WHERE oms_portal.organization_id = o.id
                AND oms_portal.key = 'org.tax_practice.client_portal'
                AND oms_portal.turned_off_at IS NULL
            ) THEN 'tax_client_portal' END
          ]::text[], NULL) AS active_capabilities
        FROM matched_site s
        JOIN #{target}.organizations o
          ON o.id = s.organization_id AND o.status = 'active'
        LEFT JOIN #{target}.companies c
          ON c.id = s.company_id AND c.organization_id = s.organization_id
        WHERE s.status = 'published'
          AND (
            (
              s.company_id IS NULL
              AND EXISTS (
                SELECT 1 FROM #{target}.organization_module_switches oms
                WHERE oms.organization_id = o.id
                  AND oms.key = 'org.website.publishing'
                  AND oms.turned_off_at IS NULL
              )
            )
            OR (
              s.company_id IS NOT NULL
              AND c.id IS NOT NULL
              AND c.active = true
              AND (c.payroll_environment = 'live' OR c.demo = true OR COALESCE(c.test_workspace_purpose, '') = 'demo')
              AND EXISTS (
                SELECT 1 FROM #{target}.company_module_switches cms
                WHERE cms.company_id = c.id
                  AND cms.key = 'company.website.publishing'
                  AND cms.turned_off_at IS NULL
              )
            )
          )
        LIMIT 1
      $$;

      REVOKE ALL ON FUNCTION #{signature} FROM PUBLIC;

      DO $tenant_domain_resolve_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{signature} TO payroll_app;
        END IF;
      END;
      $tenant_domain_resolve_grants$;
    SQL
  end

  def self.drop_guc_reader_sql(schema)
    target = PG::Connection.quote_ident(schema)
    "DROP FUNCTION IF EXISTS #{target}.#{WEBSITE_COMPANY_ID_READER_SIGNATURE};"
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      DROP FUNCTION IF EXISTS #{target}.#{DOMAIN_RESOLVE_SIGNATURE};
      DROP FUNCTION IF EXISTS #{target}.#{APPEND_SIGNATURE};
      DROP TRIGGER IF EXISTS #{SITE_GUARD_TRIGGER_NAME} ON #{target}.tenant_sites;
      DROP FUNCTION IF EXISTS #{target}.#{SITE_GUARD_FUNCTION_SIGNATURE};
      DROP TRIGGER IF EXISTS website_audit_logs_append_only ON #{target}.#{AUDIT_TABLE};
      DROP TRIGGER IF EXISTS website_audit_logs_no_truncate ON #{target}.#{AUDIT_TABLE};
      DROP FUNCTION IF EXISTS #{target}.#{AUDIT_TRIGGER_FUNCTION_SIGNATURE};
    SQL
  end
end
