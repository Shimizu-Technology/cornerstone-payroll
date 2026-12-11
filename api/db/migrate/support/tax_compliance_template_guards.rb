# frozen_string_literal: true

require "pg"

# Database guards for versioned Tax compliance templates and policy lookup (p4.01).
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   organization_id.
# - guard_tax_compliance_template_change (BEFORE UPDATE OR DELETE on
#   tax_compliance_templates, SECURITY INVOKER with pinned search_path):
#   * draft rows may be edited, deleted, or published to active (never moved
#     directly to superseded).
#   * active rows are immutable on all legal/version columns; the ONLY
#     permitted update is transitioning status to 'superseded' with
#     superseded_at set. Active rows may never be deleted.
#   * superseded rows are completely read-only and may never be updated or
#     deleted.
# - tax_practice_region_policy_lookup(organization_id): a narrow STABLE SECURITY
#   DEFINER read of only the five non-PII hosting-region policy columns on
#   tax_practice_settings so OrganizationModuleSwitchService (running in
#   Payroll's system scope) can evaluate tax_hosting_region_ready without
#   nesting scopes, spawning threads, or opening another database connection.
module TaxComplianceTemplateGuards
  TABLE = "tax_compliance_templates"
  TABLES = [ TABLE ].freeze

  GUARD_FUNCTION_NAME = "guard_tax_compliance_template_change"
  GUARD_FUNCTION_SIGNATURE = "#{GUARD_FUNCTION_NAME}()".freeze
  GUARD_TRIGGER_NAME = "tax_compliance_templates_guarded"
  GUARD_ERROR = "tax_compliance_template_guarded"
  FUNCTION_NAMES = [ GUARD_FUNCTION_NAME ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  REGION_POLICY_LOOKUP_NAME = "tax_practice_region_policy_lookup"
  REGION_POLICY_LOOKUP_SIGNATURE = "#{REGION_POLICY_LOOKUP_NAME}(bigint)".freeze
  REGION_POLICY_LOOKUP_ATTRIBUTES = {
    security_definer: true, config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ]
  }.freeze
  SYSTEM_RLS_MODES = %w[system tax_system website_system].freeze

  IMMUTABLE_COLUMNS = %w[
    id organization_id template_key consent_kind version title body_text body_sha256
    default_expiry_days change_note supersedes_id effective_at created_by_id published_by_id created_at
  ].freeze

  def self.organization_trigger_name(table = TABLE)
    "#{table}_organization_pinned"
  end

  def self.schema_sql(schema)
    "#{template_guards_sql}\n#{region_policy_lookup_sql(schema)}"
  end

  def self.template_guards_sql
    immutable = ->(row) { "(#{IMMUTABLE_COLUMNS.map { |column| "#{row}.#{column}" }.join(', ')})" }
    <<~SQL
      CREATE OR REPLACE TRIGGER #{organization_trigger_name}
        BEFORE UPDATE OF organization_id ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{GUARD_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          IF OLD.status <> 'draft' THEN
            RAISE EXCEPTION '#{GUARD_ERROR}: published compliance templates cannot be deleted'
              USING ERRCODE = 'insufficient_privilege';
          END IF;
          RETURN OLD;
        END IF;

        IF OLD.status = 'draft' THEN
          IF NEW.status = 'superseded' THEN
            RAISE EXCEPTION '#{GUARD_ERROR}: draft compliance templates cannot transition directly to superseded'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN NEW;
        END IF;

        IF OLD.status = 'superseded' THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: superseded compliance templates are immutable'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF #{immutable.call('NEW')} IS DISTINCT FROM #{immutable.call('OLD')} THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: active compliance template terms are immutable'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF NEW.status <> 'superseded' OR NEW.superseded_at IS NULL THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: an active compliance template can only transition to superseded with superseded_at'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{GUARD_TRIGGER_NAME}
        BEFORE UPDATE OR DELETE ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{GUARD_FUNCTION_NAME}();
    SQL
  end

  def self.region_policy_lookup_sql(schema)
    target = PG::Connection.quote_ident(schema)
    signature = "#{target}.#{REGION_POLICY_LOOKUP_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{REGION_POLICY_LOOKUP_NAME}(p_organization_id bigint)
      RETURNS TABLE (
        hosting_region_policy text,
        expected_storage_region text,
        expected_backup_region text,
        expected_scan_region text,
        expected_database_region text
      )
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT s.hosting_region_policy::text,
               s.expected_storage_region::text,
               s.expected_backup_region::text,
               s.expected_scan_region::text,
               s.expected_database_region::text
        FROM #{target}.tax_practice_settings s
        WHERE p_organization_id IS NOT NULL
          AND s.organization_id = p_organization_id
          AND (
            coalesce(current_setting('app.rls_mode', true), '') IN (#{SYSTEM_RLS_MODES.map { |mode| "'#{mode}'" }.join(', ')})
            OR (
              coalesce(#{target}.app_try_organization_id(), s.organization_id) = s.organization_id
              AND (
                #{target}.app_try_company_id() IS NULL
                OR EXISTS (
                  SELECT 1 FROM #{target}.companies c
                  WHERE c.id = #{target}.app_try_company_id() AND c.organization_id = s.organization_id
                )
              )
            )
          )
        LIMIT 1
      $$;

      REVOKE ALL ON FUNCTION #{signature} FROM PUBLIC;

      DO $tax_practice_region_policy_lookup_grants$
      BEGIN
        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'payroll_app') THEN
          GRANT EXECUTE ON FUNCTION #{signature} TO payroll_app;
        END IF;
      END;
      $tax_practice_region_policy_lookup_grants$;
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP FUNCTION IF EXISTS #{target}.#{REGION_POLICY_LOOKUP_SIGNATURE};",
      "DROP TRIGGER IF EXISTS #{GUARD_TRIGGER_NAME} ON #{target}.#{TABLE};",
      "DROP TRIGGER IF EXISTS #{organization_trigger_name} ON #{target}.#{TABLE};",
      "DROP FUNCTION IF EXISTS #{target}.#{GUARD_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
