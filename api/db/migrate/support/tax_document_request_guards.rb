# frozen_string_literal: true

require "pg"

# Database guards for the documents a Tax firm asks a client for
# (tax_document_requests, p2.56).
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   organization_id. The composite foreign keys keep a request on its own
#   organization's return and that return's client, and its file on the same
#   return.
# - guard_tax_document_request_change (BEFORE INSERT OR UPDATE OR DELETE):
#   outside the Tax system scope a request never moves to another client or
#   return and is never removed (it is cancelled). A portal session never
#   adds one and may do exactly one thing to its own: turn a needed request
#   into a received one, with a live file sent from the portal to the same
#   return that no virus check has refused.
module TaxDocumentRequestGuards
  TABLE = "tax_document_requests"
  # What a portal session's one allowed change may touch.
  PORTAL_EDITABLE_COLUMNS = %w[status received_at received_via tax_return_document_id file_problem updated_at].freeze

  GUARD_FUNCTION_NAME = "guard_tax_document_request_change"
  GUARD_FUNCTION_SIGNATURE = "#{GUARD_FUNCTION_NAME}()".freeze
  GUARD_TRIGGER_NAME = "tax_document_requests_guarded"
  ORGANIZATION_TRIGGER_NAME = "#{TABLE}_organization_pinned".freeze
  GUARD_ERROR = "tax_document_request_guarded"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  FUNCTION_NAMES = [ GUARD_FUNCTION_NAME ].freeze

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    editable = PORTAL_EDITABLE_COLUMNS.map { |column| " - '#{column}'" }.join
    <<~SQL
      CREATE OR REPLACE TRIGGER #{ORGANIZATION_TRIGGER_NAME}
        BEFORE UPDATE OF organization_id ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();

      CREATE OR REPLACE FUNCTION #{GUARD_FUNCTION_NAME}()
      RETURNS trigger
      LANGUAGE plpgsql
      SET search_path = pg_catalog, pg_temp
      AS $$
      BEGIN
        IF COALESCE(current_setting('app.rls_mode', true), '') = 'tax_system'
          AND #{target}.app_try_tax_scope() IS NOT DISTINCT FROM 'system' THEN
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          END IF;
          RETURN NEW;
        END IF;

        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a document request is cancelled, never removed'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF TG_OP = 'UPDATE' AND (NEW.tax_client_id IS DISTINCT FROM OLD.tax_client_id
          OR NEW.tax_return_id IS DISTINCT FROM OLD.tax_return_id) THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a document request stays on its return'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF #{target}.app_try_tax_scope() IS DISTINCT FROM 'portal' THEN
          RETURN NEW;
        END IF;

        IF TG_OP = 'INSERT' THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: only the tax firm asks for a document'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF OLD.status IS DISTINCT FROM 'needed' OR NEW.status IS DISTINCT FROM 'received'
          OR NEW.received_via IS DISTINCT FROM 'portal'
          OR (to_jsonb(NEW)#{editable}) IS DISTINCT FROM (to_jsonb(OLD)#{editable})
          OR NOT EXISTS (
            SELECT 1 FROM #{target}.tax_return_documents d
            WHERE d.id = NEW.tax_return_document_id AND d.organization_id = NEW.organization_id
              AND d.tax_return_id = NEW.tax_return_id AND d.tax_client_id = NEW.tax_client_id
              AND d.upload_source = 'portal' AND d.deleted_at IS NULL
              AND d.scan_status IN ('pending', 'not_scanned', 'clean')
          ) THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a portal session only answers a needed request with its own upload'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
      END;
      $$;

      CREATE OR REPLACE TRIGGER #{GUARD_TRIGGER_NAME}
        BEFORE INSERT OR UPDATE OR DELETE ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{GUARD_FUNCTION_NAME}();
    SQL
  end

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP TRIGGER IF EXISTS #{GUARD_TRIGGER_NAME} ON #{target}.#{TABLE};",
      "DROP TRIGGER IF EXISTS #{ORGANIZATION_TRIGGER_NAME} ON #{target}.#{TABLE};",
      "DROP FUNCTION IF EXISTS #{target}.#{GUARD_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
