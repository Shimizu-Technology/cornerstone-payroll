# frozen_string_literal: true

require "pg"

# Database-level append-only enforcement for `audit_logs` (WISP addendum G-8,
# hardened in #943).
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
#      only to `payroll_app` (and the owner). Requires `app.rls_mode = 'system'`
#      and distinct existing source and destination organizations.
#
# Why this design is sound (#943):
# - In #939, the function trusted an external `UPDATE companies` and only
#   verified `companies.organization_id = dest` plus `companies.xmin` in the
#   current transaction, so a no-op write on `companies` by `payroll_app` in
#   system mode could satisfy the check without moving the company.
# - Now the SECURITY DEFINER function performs the company move itself:
#   `UPDATE companies SET organization_id = dest WHERE id = p_company AND
#   organization_id = p_source`. Because `p_source <> p_dest` is checked first,
#   a row matches if and only if the company currently belongs to `p_source`
#   and is genuinely moving to `p_dest` right now; a no-op write cannot pass.
# - The company move, the `audit_logs.organization_id` rehome, and the appended
#   `audit_logs#rehomed` trace execute atomically: any error rolls back all
#   three together (including the transaction-local maintenance GUC).
# - The `audit_logs_append_only` trigger independently verifies that only
#   `organization_id` changes via `(to_jsonb(OLD) - 'organization_id') =
#   (to_jsonb(NEW) - 'organization_id')` and that the company now belongs to
#   `NEW.organization_id`, keeping every audit payload column immutable.
# - Every successful call unconditionally appends an immutable
#   `audit_logs#rehomed` row with server-generated `system_job` actor fields,
#   `session_user`, source/destination organization ids, and the rehomed row
#   count, so no rehome can happen silently. The guarantee is one-way: a real
#   rehome always leaves this row, but payroll_app can INSERT audit rows, so a
#   row with this action alone doesn't prove a rehome happened.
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
    "#{trigger_and_table_grants_sql(schema)}\n#{rehome_function_sql(schema)}"
  end

  def self.trigger_and_table_grants_sql(schema)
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

      REVOKE ALL ON TABLE #{target}.audit_logs FROM PUBLIC;

      DO $audit_table_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          REVOKE UPDATE, DELETE, TRUNCATE ON TABLE #{target}.audit_logs FROM payroll_app;
        END IF;
      END;
      $audit_table_grants$;
    SQL
  end

  def self.rehome_function_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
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
        v_company_name text;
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

        -- Perform the company organization move inside the definer function so
        -- audit_logs can only be rehomed as part of a real source -> destination
        -- move. Because source and destination are distinct, a no-op write on
        -- companies cannot satisfy WHERE organization_id = p_source_organization_id.
        UPDATE #{target}.companies
        SET organization_id = p_destination_organization_id,
            updated_at = pg_catalog.timezone('UTC', CURRENT_TIMESTAMP)
        WHERE id = p_company_id
          AND organization_id = p_source_organization_id
        RETURNING name INTO v_company_name;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'company % does not belong to source organization %', p_company_id, p_source_organization_id
            USING ERRCODE = 'check_violation';
        END IF;

        PERFORM pg_catalog.set_config('#{MAINTENANCE_OP_GUC}', '#{REHOME_OP_VALUE}', true);
        UPDATE #{target}.audit_logs
        SET organization_id = p_destination_organization_id
        WHERE company_id = p_company_id
          AND organization_id = p_source_organization_id;

        GET DIAGNOSTICS v_updated = ROW_COUNT;

        PERFORM pg_catalog.set_config('#{MAINTENANCE_OP_GUC}', '', true);

        INSERT INTO #{target}.audit_logs (
          action,
          actor_type,
          actor_name,
          actor_role,
          company_id,
          organization_id,
          record_type,
          record_id,
          subject_name,
          event_category,
          metadata,
          created_at
        ) VALUES (
          'audit_logs#rehomed',
          'system_job',
          '#{REHOME_NAME}',
          'system_job',
          p_company_id,
          p_destination_organization_id,
          'companies',
          p_company_id,
          v_company_name,
          'activity',
          pg_catalog.jsonb_build_object(
            'company_id', p_company_id,
            'source_organization_id', p_source_organization_id,
            'destination_organization_id', p_destination_organization_id,
            'rehomed_count', v_updated,
            'session_user', session_user::text
          ),
          pg_catalog.timezone('UTC', CURRENT_TIMESTAMP)
        );

        RETURN v_updated;
      END;
      $$;

      REVOKE ALL ON FUNCTION #{qualified_rehome_signature(schema)} FROM PUBLIC;

      DO $audit_rehome_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{qualified_rehome_signature(schema)} TO payroll_app;
        END IF;
      END;
      $audit_rehome_grants$;
    SQL
  end

  # Restores PR #939's version of rehome_company_audit_logs for migration rollback.
  def self.legacy_v1_rehome_function_sql(schema)
    target = PG::Connection.quote_ident(schema)
    <<~SQL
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

      DO $audit_rehome_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{qualified_rehome_signature(schema)} TO payroll_app;
        END IF;
      END;
      $audit_rehome_grants$;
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
