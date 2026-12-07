# frozen_string_literal: true

require "pg"

# Database guards for the Tax Client Master and service catalog (#971).
#
# - refuse_tax_organization_change (BEFORE UPDATE OF organization_id on every
#   Tax Client Master table): a row never moves to another organization,
#   whoever runs the update, including the Tax system scope. Child tables are
#   also pinned by their composite (parent_id, organization_id) foreign keys.
# - protect_internal_tax_client (BEFORE UPDATE OR DELETE on tax_clients): the
#   firm's internal client keeps its system_kind and is never deleted; the
#   tax_clients_internal_not_archived check keeps it unarchived.
# - tax_intake_match_email_digest(organization_id, normalized_email): a narrow
#   STABLE SECURITY DEFINER lookup returning only the matching active client's
#   id (never PII), so public intake can stage a submission against an
#   existing client without reading tax_clients.
# - company_has_tax_or_website_links(company_id): a narrow STABLE SECURITY
#   DEFINER boolean for OrganizationCompanyTransfer#blockers (p2.08), true when
#   any tax client links to the company. p3.05 extends it to company-scoped
#   Website sites.
#
# Both functions answer before any tenant scope and in the system scopes; in
# a Tax scope only for that scope's organization, and in a Payroll company
# scope only for that company.
module TaxClientMasterGuards
  TABLES = %w[
    tax_clients tax_client_contacts tax_dependents practice_service_types practice_service_tasks tax_client_service_types
  ].freeze

  ORGANIZATION_TRIGGER_FUNCTION_NAME = "refuse_tax_organization_change"
  ORGANIZATION_TRIGGER_FUNCTION_SIGNATURE = "#{ORGANIZATION_TRIGGER_FUNCTION_NAME}()".freeze
  INTERNAL_TRIGGER_FUNCTION_NAME = "protect_internal_tax_client"
  INTERNAL_TRIGGER_FUNCTION_SIGNATURE = "#{INTERNAL_TRIGGER_FUNCTION_NAME}()".freeze
  INTERNAL_TRIGGER_NAME = "tax_clients_internal_protected"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  EMAIL_MATCH_NAME = "tax_intake_match_email_digest"
  EMAIL_MATCH_SIGNATURE = "#{EMAIL_MATCH_NAME}(bigint, text)".freeze
  COMPANY_LINKS_NAME = "company_has_tax_or_website_links"
  COMPANY_LINKS_SIGNATURE = "#{COMPANY_LINKS_NAME}(bigint)".freeze
  FUNCTION_ATTRIBUTES = {
    security_definer: true, config: [ "search_path=pg_catalog, pg_temp", "row_security=off" ]
  }.freeze
  SYSTEM_RLS_MODES = %w[system tax_system website_system].freeze

  def self.organization_trigger_name(table)
    "#{table}_organization_pinned"
  end

  def self.schema_sql(schema)
    [ trigger_sql, email_match_sql(schema), company_links_sql(schema) ].join("\n")
  end

  def self.trigger_sql
    organization_triggers = TABLES.map do |table|
      <<~SQL
        CREATE OR REPLACE TRIGGER #{organization_trigger_name(table)}
          BEFORE UPDATE OF organization_id ON #{table}
          FOR EACH ROW EXECUTE FUNCTION #{ORGANIZATION_TRIGGER_FUNCTION_NAME}();
      SQL
    end
    <<~SQL
      CREATE OR REPLACE FUNCTION #{ORGANIZATION_TRIGGER_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF OLD.organization_id IS DISTINCT FROM NEW.organization_id THEN
          RAISE EXCEPTION '% rows never move to another organization', TG_TABLE_NAME
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      #{organization_triggers.join("\n")}
      CREATE OR REPLACE FUNCTION #{INTERNAL_TRIGGER_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          IF OLD.system_kind IS NOT NULL THEN
            RAISE EXCEPTION 'The internal firm client cannot be deleted'
              USING ERRCODE = 'check_violation';
          END IF;
          RETURN OLD;
        END IF;
        IF OLD.system_kind IS DISTINCT FROM NEW.system_kind THEN
          RAISE EXCEPTION 'A tax client''s system_kind is set at creation and cannot be changed'
            USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{INTERNAL_TRIGGER_NAME}
        BEFORE UPDATE OR DELETE ON tax_clients
        FOR EACH ROW EXECUTE FUNCTION #{INTERNAL_TRIGGER_FUNCTION_NAME}();
    SQL
  end

  def self.email_match_sql(schema)
    target = PG::Connection.quote_ident(schema)
    signature = "#{target}.#{EMAIL_MATCH_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{EMAIL_MATCH_NAME}(p_organization_id bigint, p_normalized_email text)
      RETURNS bigint
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT c.id
        FROM #{target}.tax_clients c
        WHERE p_organization_id IS NOT NULL AND nullif(btrim(p_normalized_email), '') IS NOT NULL
          AND c.organization_id = p_organization_id
          AND c.system_kind IS NULL AND c.archived_at IS NULL
          AND lower(btrim(c.email)) = lower(btrim(p_normalized_email))
          AND #{scope_predicate(target, 'c.organization_id')}
        ORDER BY c.id
        LIMIT 1
      $$;

      #{grant_sql(signature, EMAIL_MATCH_NAME)}
    SQL
  end

  def self.company_links_sql(schema)
    target = PG::Connection.quote_ident(schema)
    signature = "#{target}.#{COMPANY_LINKS_SIGNATURE}"
    <<~SQL
      CREATE OR REPLACE FUNCTION #{COMPANY_LINKS_NAME}(p_company_id bigint)
      RETURNS boolean
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = pg_catalog, pg_temp
      SET row_security = off
      AS $$
        SELECT coalesce((
          SELECT EXISTS (
            SELECT 1 FROM #{target}.tax_clients c
            WHERE c.linked_company_id = co.id AND c.organization_id = co.organization_id
          )
          FROM #{target}.companies co
          WHERE p_company_id IS NOT NULL AND co.id = p_company_id
            AND #{scope_predicate(target, 'co.organization_id', company: 'co.id')}
        ), false)
      $$;

      #{grant_sql(signature, COMPANY_LINKS_NAME)}
    SQL
  end

  # Before any scope (both GUCs unset) and in the system scopes: any
  # organization. In a Tax scope: only its organization. In a Payroll company
  # scope: only that company's organization, and with company: only that
  # company.
  def self.scope_predicate(target, organization, company: nil)
    company_match = if company
      "#{target}.app_try_company_id() = #{company}"
    else
      "EXISTS (SELECT 1 FROM #{target}.companies sc WHERE sc.id = #{target}.app_try_company_id() AND sc.organization_id = #{organization})"
    end
    <<~SQL.squish
      (
        coalesce(current_setting('app.rls_mode', true), '') IN (#{SYSTEM_RLS_MODES.map { |mode| "'#{mode}'" }.join(', ')})
        OR (
          coalesce(#{target}.app_try_organization_id(), #{organization}) = #{organization}
          AND (#{target}.app_try_company_id() IS NULL OR #{company_match})
        )
      )
    SQL
  end
  private_class_method :scope_predicate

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
    triggers = TABLES.map { |table| "DROP TRIGGER IF EXISTS #{organization_trigger_name(table)} ON #{target}.#{table};" }
    [
      "DROP FUNCTION IF EXISTS #{target}.#{COMPANY_LINKS_SIGNATURE};",
      "DROP FUNCTION IF EXISTS #{target}.#{EMAIL_MATCH_SIGNATURE};",
      "DROP TRIGGER IF EXISTS #{INTERNAL_TRIGGER_NAME} ON #{target}.tax_clients;",
      "DROP FUNCTION IF EXISTS #{target}.#{INTERNAL_TRIGGER_FUNCTION_SIGNATURE};",
      *triggers,
      "DROP FUNCTION IF EXISTS #{target}.#{ORGANIZATION_TRIGGER_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
