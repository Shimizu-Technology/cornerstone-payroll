# frozen_string_literal: true

require "pg"

# Database guards for the Phase 4 legacy Tax ID crosswalk (#994).
#
# legacy_tax_id_mappings records which native row each migrated
# cornerstone-tax row became, per organization, so a rerun finds it again and
# the legacy redirects (p4.06) and Payroll remaps (p4.04) can translate old
# IDs. Its Tax policies (RLS_TAX_PROTECTED_TABLES) admit only that
# organization's Tax staff and the audited Tax system scope.
#
# - refuse_tax_organization_change (from TaxClientMasterGuards) pins
#   organization_id.
# - guard_legacy_tax_id_mapping_change (BEFORE UPDATE): an entry's ID, entity
#   type, legacy ID, native ID and creation time never change, whoever runs
#   the update. A wrong entry is deleted and recorded again, never repointed.
module LegacyTaxIdMappingGuards
  TABLE = "legacy_tax_id_mappings"
  # tax_client, practice_service_type, practice_service_task and tax_return
  # are recorded by p4.02; practice_operation_template_task and tax_user by
  # p4.03. Every one is a bigint primary key in Payroll.
  ENTITY_TYPES = %w[
    tax_client practice_service_type practice_service_task practice_operation_template_task tax_return tax_user
  ].freeze
  # Two legacy logins may belong to one Payroll user, so only tax_user may
  # share a native ID; every other native row has exactly one legacy row.
  SHARED_NATIVE_ENTITY_TYPES = %w[tax_user].freeze
  # Tables 1-12 targets that had no legacy_source_id before p4.02. The
  # importer finds a migrated row again by (organization_id, legacy_source_id).
  LEGACY_SOURCE_TABLES = %w[
    tax_client_contacts tax_dependents tax_intake_submissions tax_return_documents tax_return_income_sources
    tax_return_workflow_events
  ].freeze

  GUARD_FUNCTION_NAME = "guard_legacy_tax_id_mapping_change"
  GUARD_FUNCTION_SIGNATURE = "#{GUARD_FUNCTION_NAME}()".freeze
  GUARD_TRIGGER_NAME = "legacy_tax_id_mappings_guarded"
  GUARD_ERROR = "legacy_tax_id_mapping_guarded"
  TRIGGER_FUNCTION_ATTRIBUTES = { security_definer: false, config: [ "search_path=pg_catalog, pg_temp" ] }.freeze
  FUNCTION_NAMES = [ GUARD_FUNCTION_NAME ].freeze
  IDENTITY_COLUMNS = %w[id entity_type legacy_id native_id created_at].freeze

  def self.organization_trigger_name
    "#{TABLE}_organization_pinned"
  end

  def self.schema_sql(_schema)
    changed = IDENTITY_COLUMNS.map { |column| "NEW.#{column} IS DISTINCT FROM OLD.#{column}" }.join("\n          OR ")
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
        IF #{changed} THEN
          RAISE EXCEPTION '#{GUARD_ERROR}: a crosswalk entry never changes; delete it and record it again'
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
      "DROP TRIGGER IF EXISTS #{organization_trigger_name} ON #{target}.#{TABLE};",
      "DROP FUNCTION IF EXISTS #{target}.#{GUARD_FUNCTION_SIGNATURE};"
    ].join("\n")
  end
end
