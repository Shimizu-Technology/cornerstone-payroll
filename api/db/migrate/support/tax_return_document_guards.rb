# frozen_string_literal: true

require "pg"

# Database guards for the private Tax Documents Vault (#973).
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   organization_id. The composite (tax_client_id, organization_id),
#   (tax_return_id, organization_id) and (tax_return_id, tax_client_id,
#   organization_id) foreign keys keep a document on its own organization's
#   return and on that return's client, so the portal's client check can't be
#   pointed at another client's file.
# - guard_tax_return_document_change (BEFORE INSERT OR UPDATE OR DELETE):
#   outside the Tax system scope (the scan job), a document is inserted only
#   as pending, in quarantine, with no vault key; its scan state, file
#   identity, client and return never change; a vault or quarantine key may
#   only be cleared once the document is deleted; a deletion is never undone;
#   and rows are never hard-deleted. So no runtime caller, staff included,
#   can mark a file clean, point it at another object, or erase its trail.
module TaxReturnDocumentGuards
  TABLE = "tax_return_documents"
  TABLES = [ TABLE ].freeze

  GUARD_FUNCTION_NAME = "guard_tax_return_document_change"
  GUARD_FUNCTION_SIGNATURE = "#{GUARD_FUNCTION_NAME}()".freeze
  GUARD_TRIGGER_NAME = "tax_return_documents_guarded"
  GUARD_ERROR = "tax_return_document_guarded"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  FUNCTION_NAMES = [ GUARD_FUNCTION_NAME ].freeze

  # Columns only the Tax system scope may change after insert.
  SCAN_OWNED_COLUMNS = %w[
    scan_status scanned_at checksum_sha256 byte_size content_type filename tax_client_id tax_return_id uploaded_by_id
    upload_source legacy_uploaded_by_name created_at
  ].freeze

  def self.organization_trigger_name(table = TABLE)
    "#{table}_organization_pinned"
  end

  def self.schema_sql(schema)
    target = PG::Connection.quote_ident(schema)
    changed = SCAN_OWNED_COLUMNS.map { |column| "NEW.#{column} IS DISTINCT FROM OLD.#{column}" }.join("\n          OR ")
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
        IF COALESCE(current_setting('app.rls_mode', true), '') = 'tax_system'
          AND #{target}.app_try_tax_scope() IS NOT DISTINCT FROM 'system' THEN
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          END IF;
          RETURN NEW;
        END IF;

        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: Tax documents are deleted by tombstone, never removed'
            USING ERRCODE = 'insufficient_privilege';
        END IF;

        IF TG_OP = 'INSERT' THEN
          IF NEW.scan_status IS DISTINCT FROM 'pending' OR NEW.storage_key IS NOT NULL OR NEW.quarantine_key IS NULL
            OR NEW.scanned_at IS NOT NULL OR NEW.deleted_at IS NOT NULL OR NEW.deleted_by_id IS NOT NULL
            OR NEW.legacy_uploaded_by_name IS NOT NULL THEN
            RAISE EXCEPTION '#{GUARD_ERROR}: a new Tax document starts pending in quarantine'
              USING ERRCODE = 'insufficient_privilege';
          END IF;
          RETURN NEW;
        END IF;

        IF #{changed} THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: scan state and file identity change only in the Tax system scope'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF (NEW.storage_key IS DISTINCT FROM OLD.storage_key AND NOT (NEW.storage_key IS NULL AND NEW.deleted_at IS NOT NULL))
          OR (NEW.quarantine_key IS DISTINCT FROM OLD.quarantine_key
            AND NOT (NEW.quarantine_key IS NULL AND NEW.deleted_at IS NOT NULL)) THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: storage keys are cleared only after deletion'
            USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF OLD.deleted_at IS NOT NULL AND (NEW.deleted_at IS DISTINCT FROM OLD.deleted_at
          OR NEW.deleted_by_id IS DISTINCT FROM OLD.deleted_by_id) THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a deleted Tax document stays deleted'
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
      "DROP TRIGGER IF EXISTS #{organization_trigger_name} ON #{target}.#{TABLE};",
      "DROP FUNCTION IF EXISTS #{target}.#{GUARD_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
