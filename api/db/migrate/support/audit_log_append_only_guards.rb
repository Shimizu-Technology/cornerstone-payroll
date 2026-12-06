# frozen_string_literal: true

require "pg"

# Database-level append-only enforcement for `audit_logs` (WISP addendum G-8).
#
# Defense in depth:
# 1. Privilege layer: revokes UPDATE, DELETE, TRUNCATE on `audit_logs` from
#    `payroll_app` (and revokes all table privileges from PUBLIC).
# 2. Trigger layer: `audit_logs_append_only` (BEFORE UPDATE OR DELETE) and
#    `audit_logs_no_truncate` (BEFORE TRUNCATE) refuse mutations even if
#    privileges drift or when running as the table owner without an explicit
#    maintenance escape hatch.
# 3. Escape hatches:
#    - Owner-only maintenance escape hatch: requires BOTH `current_user` and
#      `session_user` to hold the `audit_logs` table owner role AND transaction-
#      local `app.audit_log_owner_escape_hatch = 'allow_owner_mutation'`.
#      `payroll_app` can never satisfy this even if it sets the GUC.
#    - Narrowly scoped organization-transfer rehome: `rehome_company_audit_logs`
#      is a SECURITY DEFINER function owned by the migration owner with
#      `search_path = pg_catalog, pg_temp` and `row_security = off`. Granted
#      only to `payroll_app` (and the owner). Requires `app.rls_mode = 'system'`,
#      verifies both organizations exist and that the company was moved to the
#      destination organization in the current transaction (top-level XID or an
#      in-progress subtransaction of it, `FOR KEY SHARE`), and updates ONLY
#      `organization_id` while the trigger verifies every other column on
#      `audit_logs` is unchanged via `to_jsonb(OLD) - 'organization_id'`.
module AuditLogAppendOnlyGuards
  REHOME_NAME = "rehome_company_audit_logs"
  REHOME_ARGS = "(bigint, bigint, bigint)"
  REHOME_SIGNATURE = "#{REHOME_NAME}#{REHOME_ARGS}".freeze

  OWNER_ESCAPE_HATCH_GUC = "app.audit_log_owner_escape_hatch"
  OWNER_ESCAPE_HATCH_VALUE = "allow_owner_mutation"
  MAINTENANCE_OP_GUC = "app.audit_log_maintenance_op"
  REHOME_OP_VALUE = "rehome_company_organization"

  def self.qualified_rehome_signature(schema)
    "#{PG::Connection.quote_ident(schema)}.#{REHOME_SIGNATURE}"
  end

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      CREATE OR REPLACE FUNCTION protect_audit_logs_append_only()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      DECLARE
        v_owner oid;
        v_current_is_owner boolean;
        v_session_is_owner boolean;
        v_escape_hatch text := COALESCE(current_setting('#{OWNER_ESCAPE_HATCH_GUC}', true), '');
        v_maintenance_op text := COALESCE(current_setting('#{MAINTENANCE_OP_GUC}', true), '');
      BEGIN
        SELECT relowner INTO v_owner FROM pg_class WHERE oid = TG_RELID;
        v_current_is_owner := COALESCE(pg_has_role(current_user, v_owner, 'USAGE'), false);
        v_session_is_owner := COALESCE(pg_has_role(session_user, v_owner, 'USAGE'), false);

        IF v_current_is_owner AND v_session_is_owner AND v_escape_hatch = '#{OWNER_ESCAPE_HATCH_VALUE}' THEN
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          ELSIF TG_OP = 'UPDATE' THEN
            RETURN NEW;
          ELSE
            RETURN NULL;
          END IF;
        END IF;

        IF TG_OP = 'UPDATE'
          AND v_current_is_owner
          AND v_maintenance_op = '#{REHOME_OP_VALUE}'
          AND OLD.company_id IS NOT NULL
          AND NEW.organization_id IS NOT NULL
          AND OLD.organization_id IS DISTINCT FROM NEW.organization_id
          AND (to_jsonb(OLD) - 'organization_id') = (to_jsonb(NEW) - 'organization_id')
          AND EXISTS (
            SELECT 1 FROM #{target}.companies c
            WHERE c.id = OLD.company_id AND c.organization_id = NEW.organization_id
          ) THEN
          RETURN NEW;
        END IF;

        RAISE EXCEPTION 'audit_logs are append-only and cannot be modified or deleted'
          USING ERRCODE = 'check_violation';
      END;
      $$;

      CREATE OR REPLACE TRIGGER audit_logs_append_only
        BEFORE UPDATE OR DELETE ON audit_logs
        FOR EACH ROW EXECUTE FUNCTION protect_audit_logs_append_only();

      CREATE OR REPLACE TRIGGER audit_logs_no_truncate
        BEFORE TRUNCATE ON audit_logs
        FOR EACH STATEMENT EXECUTE FUNCTION protect_audit_logs_append_only();

      CREATE OR REPLACE FUNCTION #{REHOME_NAME}(
        p_company_id bigint,
        p_source_organization_id bigint,
        p_destination_organization_id bigint
      )
      RETURNS bigint
      LANGUAGE plpgsql
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
      DECLARE
        v_company_xmin xid;
        v_current_xid xid8;
        v_age_delta bigint;
        v_updated bigint := 0;
      BEGIN
        IF p_company_id IS NULL OR p_source_organization_id IS NULL OR p_destination_organization_id IS NULL THEN
          RAISE EXCEPTION 'rehome_company_audit_logs requires company, source organization, and destination organization ids'
            USING ERRCODE = 'check_violation';
        END IF;

        IF p_source_organization_id = p_destination_organization_id THEN
          RAISE EXCEPTION 'rehome_company_audit_logs requires distinct source and destination organizations'
            USING ERRCODE = 'check_violation';
        END IF;

        IF current_setting('app.rls_mode', true) IS DISTINCT FROM 'system' THEN
          RAISE EXCEPTION 'rehome_company_audit_logs requires system RLS mode'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF NOT EXISTS (SELECT 1 FROM #{target}.organizations WHERE id = p_source_organization_id)
          OR NOT EXISTS (SELECT 1 FROM #{target}.organizations WHERE id = p_destination_organization_id) THEN
          RAISE EXCEPTION 'rehome_company_audit_logs requires existing source and destination organizations'
            USING ERRCODE = 'check_violation';
        END IF;

        SELECT xmin INTO v_company_xmin
        FROM #{target}.companies
        WHERE id = p_company_id
          AND organization_id = p_destination_organization_id
        FOR KEY SHARE;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'company % does not belong to destination organization %', p_company_id, p_destination_organization_id
            USING ERRCODE = 'check_violation';
        END IF;

        v_current_xid := pg_current_xact_id();
        IF v_company_xmin IS DISTINCT FROM v_current_xid::xid THEN
          v_age_delta := age(v_company_xmin)::bigint - age(v_current_xid::xid)::bigint;
          IF v_age_delta > 0
            OR pg_xact_status(((v_current_xid::text::bigint - v_age_delta)::text)::xid8) IS DISTINCT FROM 'in progress' THEN
            RAISE EXCEPTION 'company % was not moved to destination organization % in the current transaction', p_company_id, p_destination_organization_id
              USING ERRCODE = 'check_violation';
          END IF;
        END IF;

        PERFORM set_config('#{MAINTENANCE_OP_GUC}', '#{REHOME_OP_VALUE}', true);
        UPDATE #{target}.audit_logs
        SET organization_id = p_destination_organization_id
        WHERE company_id = p_company_id
          AND organization_id = p_source_organization_id;

        GET DIAGNOSTICS v_updated = ROW_COUNT;

        PERFORM set_config('#{MAINTENANCE_OP_GUC}', '', true);
        RETURN v_updated;
      END;
      $$;

      REVOKE ALL ON FUNCTION #{qualified_rehome_signature(schema)} FROM PUBLIC;
      REVOKE ALL ON TABLE #{target}.audit_logs FROM PUBLIC;

      DO $audit_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE UPDATE, DELETE, TRUNCATE ON TABLE #{target}.audit_logs FROM payroll_app;
          GRANT EXECUTE ON FUNCTION #{qualified_rehome_signature(schema)} TO payroll_app;
        END IF;
      END;
      $audit_grants$;
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
      DROP TRIGGER IF EXISTS audit_logs_append_only ON #{target}.audit_logs;
      DROP TRIGGER IF EXISTS audit_logs_no_truncate ON #{target}.audit_logs;
      DROP FUNCTION IF EXISTS #{target}.protect_audit_logs_append_only();
      DROP FUNCTION IF EXISTS #{qualified_rehome_signature(schema)};

      DO $restore_audit_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app')
          AND has_table_privilege('payroll_app', '#{target}.audit_logs', 'INSERT') THEN
          GRANT UPDATE, DELETE ON TABLE #{target}.audit_logs TO payroll_app;
        END IF;
      END;
      $restore_audit_grants$;
    SQL
  end
end
