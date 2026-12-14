# frozen_string_literal: true

require "pg"

# Append-only enforcement for the isolated Tax audit log (#969), built like
# Payroll's AuditLogAppendOnlyGuards but with no runtime write grant at all.
#
# 1. Privilege layer: PUBLIC holds nothing and payroll_app holds SELECT only.
#    Every write goes through tax_audit_log_append.
# 2. Trigger layer: tax_audit_logs_append_only (BEFORE UPDATE OR DELETE) and
#    tax_audit_logs_no_truncate (BEFORE TRUNCATE) refuse every mutation even if
#    privileges drift. The only escape hatch needs BOTH current_user and
#    session_user to hold the table owner role AND the transaction-local
#    app.tax_audit_log_owner_escape_hatch = 'allow_owner_mutation', which
#    payroll_app can never satisfy.
# 3. tax_audit_log_append(...): a VOLATILE SECURITY DEFINER insert, granted to
#    payroll_app only, that decides from the caller's RLS settings what it may
#    write:
#    - Tax system scope (app.rls_mode = 'tax_system' AND app.tax_scope =
#      'system'): any organization, or none, plus occurred_at and the legacy_*
#      fields Phase 4 imports carry. A repeated (organization_id,
#      legacy_source_id) is skipped and returns the existing row's id.
#    - A Tax staff, portal or intake scope: only that scope's organization,
#      and in a portal scope only that scope's client.
#    - Payroll as_system: any organization, or none (p2.08 security events).
#    - Payroll with_company (app.rls_mode = 'company'): only the organization
#      that owns the company (tax_client route denials).
#    - No scope at all (a denial before the controller enters a scope): any
#      organization, or none, but only a denied or error outcome, so an
#      unscoped caller can't forge a success entry.
#    Any Website scope, or any other combination, raises 42501, as do
#    occurred_at and legacy_* outside the Tax system scope, so a runtime
#    caller can't backdate an entry or squat on a legacy source id.
module TaxAuditLogGuards
  TABLE = "tax_audit_logs"
  TRIGGER_FUNCTION_NAME = "protect_tax_audit_logs_append_only"
  TRIGGER_FUNCTION_SIGNATURE = "#{TRIGGER_FUNCTION_NAME}()".freeze
  # Trigger name => pg_trigger.tgtype (BEFORE UPDATE OR DELETE FOR EACH ROW;
  # BEFORE TRUNCATE FOR EACH STATEMENT).
  TRIGGERS = { "tax_audit_logs_append_only" => 27, "tax_audit_logs_no_truncate" => 34 }.freeze
  OWNER_ESCAPE_HATCH_GUC = "app.tax_audit_log_owner_escape_hatch"
  OWNER_ESCAPE_HATCH_VALUE = "allow_owner_mutation"

  APPEND_NAME = "tax_audit_log_append"
  # [parameter, type, required]. TaxAuditLog.append! calls the function with
  # named arguments, so only the order of the required ones matters.
  APPEND_PARAMETERS = [
    %w[p_organization_id bigint], %w[p_actor_type text], %w[p_event_category text], %w[p_action text],
    %w[p_outcome text], %w[p_actor_user_id bigint], %w[p_actor_label text], %w[p_http_status integer],
    %w[p_resource_type text], %w[p_resource_id text], %w[p_tax_client_id bigint], %w[p_reason text],
    %w[p_ip_address text], %w[p_user_agent text], %w[p_request_id text], %w[p_metadata jsonb],
    %w[p_occurred_at timestamptz], %w[p_legacy_source_id text], %w[p_legacy_actor_name text],
    %w[p_legacy_actor_email text]
  ].freeze
  REQUIRED_PARAMETERS = 5
  APPEND_SIGNATURE = "#{APPEND_NAME}(#{APPEND_PARAMETERS.map(&:last).join(', ')})".freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  APPEND_ATTRIBUTES = { security_definer: true, config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ] }.freeze

  def self.schema_sql(schema)
    "#{trigger_and_table_grants_sql(schema)}\n#{append_function_sql(schema)}"
  end

  def self.trigger_and_table_grants_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION #{TRIGGER_FUNCTION_NAME}()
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

        RAISE EXCEPTION 'tax_audit_logs are append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      CREATE OR REPLACE TRIGGER tax_audit_logs_append_only
        BEFORE UPDATE OR DELETE ON tax_audit_logs
        FOR EACH ROW EXECUTE FUNCTION #{TRIGGER_FUNCTION_NAME}();

      CREATE OR REPLACE TRIGGER tax_audit_logs_no_truncate
        BEFORE TRUNCATE ON tax_audit_logs
        FOR EACH STATEMENT EXECUTE FUNCTION #{TRIGGER_FUNCTION_NAME}();

      REVOKE ALL ON TABLE #{target}.#{TABLE} FROM PUBLIC;

      DO $tax_audit_table_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE #{target}.#{TABLE} FROM payroll_app;
          GRANT SELECT ON TABLE #{target}.#{TABLE} TO payroll_app;
        END IF;
      END;
      $tax_audit_table_grants$;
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
        v_tax_scope text := #{target}.app_try_tax_scope();
        v_scope_organization_id bigint := #{target}.app_try_organization_id();
        v_company_id bigint := #{target}.app_try_company_id();
        v_id bigint;
      BEGIN
        IF #{target}.app_try_website_scope() IS NOT NULL OR #{target}.app_try_website_org_scope() IS NOT NULL
          OR #{target}.app_try_website_company_scope() IS NOT NULL OR #{target}.app_try_website_public_site_id() IS NOT NULL THEN
          RAISE EXCEPTION 'tax_audit_log_append never runs in a Website scope'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF NOT (v_rls_mode = 'tax_system' AND v_tax_scope IS NOT DISTINCT FROM 'system') THEN
          IF p_occurred_at IS NOT NULL OR p_legacy_source_id IS NOT NULL
            OR p_legacy_actor_name IS NOT NULL OR p_legacy_actor_email IS NOT NULL THEN
            RAISE EXCEPTION 'tax_audit_log_append accepts occurred_at and legacy fields only in the Tax system scope'
              USING ERRCODE = 'insufficient_privilege';
          END IF;

          IF v_tax_scope IS NOT NULL THEN
            IF v_rls_mode <> '' OR v_company_id IS NOT NULL OR v_tax_scope NOT IN ('staff', 'portal', 'intake_write')
              OR v_scope_organization_id IS NULL OR p_organization_id IS DISTINCT FROM v_scope_organization_id THEN
              RAISE EXCEPTION 'tax_audit_log_append can only write the active Tax scope''s organization'
                USING ERRCODE = 'insufficient_privilege';
            END IF;
            IF v_tax_scope = 'portal' AND p_tax_client_id IS NOT NULL
              AND p_tax_client_id IS DISTINCT FROM #{target}.app_try_tax_client_id() THEN
              RAISE EXCEPTION 'tax_audit_log_append can only write the active portal scope''s client'
                USING ERRCODE = 'insufficient_privilege';
            END IF;
          ELSIF v_scope_organization_id IS NOT NULL THEN
            RAISE EXCEPTION 'tax_audit_log_append runs only in a Tax, Payroll or no scope'
              USING ERRCODE = 'insufficient_privilege';
          ELSIF v_rls_mode = 'system' THEN
            NULL;
          ELSIF v_rls_mode = 'company' AND v_company_id IS NOT NULL THEN
            IF p_organization_id IS NULL OR NOT EXISTS (
              SELECT 1 FROM #{target}.companies c WHERE c.id = v_company_id AND c.organization_id = p_organization_id
            ) THEN
              RAISE EXCEPTION 'tax_audit_log_append can only write the active company''s organization'
                USING ERRCODE = 'insufficient_privilege';
            END IF;
          ELSIF v_rls_mode = '' THEN
            IF p_outcome IS DISTINCT FROM 'denied' AND p_outcome IS DISTINCT FROM 'error' THEN
              RAISE EXCEPTION 'tax_audit_log_append records only denied or error outcomes before any scope'
                USING ERRCODE = 'insufficient_privilege';
            END IF;
          ELSE
            RAISE EXCEPTION 'tax_audit_log_append runs only in a Tax, Payroll or no scope'
              USING ERRCODE = 'insufficient_privilege';
          END IF;
        END IF;

        INSERT INTO #{target}.#{TABLE} (
          organization_id, actor_user_id, actor_type, actor_label, event_category, action, outcome,
          http_status, resource_type, resource_id, tax_client_id, reason, ip_address, user_agent,
          request_id, metadata, occurred_at, created_at, legacy_source_id, legacy_actor_name,
          legacy_actor_email
        ) VALUES (
          p_organization_id, p_actor_user_id, p_actor_type, p_actor_label, p_event_category, p_action, p_outcome,
          p_http_status, p_resource_type, p_resource_id, p_tax_client_id, p_reason, p_ip_address, p_user_agent,
          p_request_id, COALESCE(p_metadata, '{}'::jsonb), COALESCE(p_occurred_at, CURRENT_TIMESTAMP),
          CURRENT_TIMESTAMP, p_legacy_source_id, p_legacy_actor_name, p_legacy_actor_email
        )
        ON CONFLICT (organization_id, legacy_source_id) WHERE legacy_source_id IS NOT NULL DO NOTHING
        RETURNING id INTO v_id;

        IF v_id IS NULL THEN
          SELECT l.id INTO v_id FROM #{target}.#{TABLE} l
          WHERE l.organization_id = p_organization_id AND l.legacy_source_id = p_legacy_source_id;
        END IF;

        RETURN v_id;
      END;
      $$;

      REVOKE ALL ON FUNCTION #{target}.#{APPEND_SIGNATURE} FROM PUBLIC;

      DO $tax_audit_append_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{target}.#{APPEND_SIGNATURE} TO payroll_app;
        END IF;
      END;
      $tax_audit_append_grants$;
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      DROP FUNCTION IF EXISTS #{target}.#{APPEND_SIGNATURE};
      DROP TRIGGER IF EXISTS tax_audit_logs_append_only ON #{target}.#{TABLE};
      DROP TRIGGER IF EXISTS tax_audit_logs_no_truncate ON #{target}.#{TABLE};
      DROP FUNCTION IF EXISTS #{target}.#{TRIGGER_FUNCTION_SIGNATURE};
    SQL
  end
end
