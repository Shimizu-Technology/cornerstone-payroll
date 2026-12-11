# frozen_string_literal: true

require "pg"

# Database guards for versioned Tax compliance templates (p4.01).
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
module TaxComplianceTemplateGuards
  TABLE = "tax_compliance_templates"
  TABLES = [ TABLE ].freeze

  GUARD_FUNCTION_NAME = "guard_tax_compliance_template_change"
  GUARD_FUNCTION_SIGNATURE = "#{GUARD_FUNCTION_NAME}()".freeze
  GUARD_TRIGGER_NAME = "tax_compliance_templates_guarded"
  GUARD_ERROR = "tax_compliance_template_guarded"
  FUNCTION_NAMES = [ GUARD_FUNCTION_NAME ].freeze
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze

  IMMUTABLE_COLUMNS = %w[
    id organization_id template_key consent_kind version title body_text body_sha256
    default_expiry_days change_note supersedes_id effective_at created_by_id published_by_id created_at
  ].freeze

  def self.organization_trigger_name(table = TABLE)
    "#{table}_organization_pinned"
  end

  def self.schema_sql(_schema = nil)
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

  def self.drop_sql(schema)
    target = PG::Connection.quote_ident(schema)
    [
      "DROP TRIGGER IF EXISTS #{GUARD_TRIGGER_NAME} ON #{target}.#{TABLE};",
      "DROP TRIGGER IF EXISTS #{organization_trigger_name} ON #{target}.#{TABLE};",
      "DROP FUNCTION IF EXISTS #{target}.#{GUARD_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
