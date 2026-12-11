# frozen_string_literal: true

require "pg"

# Database guard for Tax Client Portal notification preferences (#984).
#
# The portal's tax_client_account_links UPDATE policy pins a portal session
# to its acting, active link (app.tax_portal_link_id). This BEFORE UPDATE
# trigger then refuses, inside a portal scope, any change to that link other
# than notification_preference and updated_at, so a portal session can never
# activate, revoke, rebind or re-authorize a link. Staff and the Tax system
# scope are unaffected.
module TaxClientPortalCoreGuards
  TABLE = TaxClientPortalGuards::TABLE
  PORTAL_EDITABLE_COLUMNS = %w[notification_preference updated_at].freeze

  GUARD_FUNCTION_NAME = "guard_tax_client_account_link_portal_update"
  GUARD_FUNCTION_SIGNATURE = "#{GUARD_FUNCTION_NAME}()".freeze
  GUARD_TRIGGER_NAME = "#{TABLE}_portal_update_guarded".freeze
  GUARD_ERROR = "tax_client_account_link_portal_guarded"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  FUNCTION_NAMES = [ GUARD_FUNCTION_NAME ].freeze

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    editable = PORTAL_EDITABLE_COLUMNS.map { |column| " - '#{column}'" }.join
    <<~SQL
      CREATE OR REPLACE FUNCTION #{GUARD_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF #{target}.app_try_tax_scope() IS DISTINCT FROM 'portal' THEN
          RETURN NEW;
        END IF;
        IF (to_jsonb(NEW)#{editable}) IS DISTINCT FROM (to_jsonb(OLD)#{editable}) THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a portal session changes only its own notification preference'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{GUARD_TRIGGER_NAME}
        BEFORE UPDATE ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{GUARD_FUNCTION_NAME}();
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP TRIGGER IF EXISTS #{GUARD_TRIGGER_NAME} ON #{target}.#{TABLE};",
      "DROP FUNCTION IF EXISTS #{target}.#{GUARD_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
