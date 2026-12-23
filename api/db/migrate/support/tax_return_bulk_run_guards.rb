# frozen_string_literal: true

require "pg"

# Database guards for bulk Tax return runs (tax_return_bulk_runs).
#
# A run belongs to one organization for life, like every mutable Tax table:
# refuse_tax_organization_change (from TaxClientMasterGuards) pins
# organization_id, whoever runs the update, the Tax system scope included.
# Its Tax policies (RLS_TAX_PROTECTED_TABLES) admit only that organization's
# Tax staff and the audited Tax system scope.
module TaxReturnBulkRunGuards
  TABLE = "tax_return_bulk_runs"

  def self.organization_trigger_name
    "#{TABLE}_organization_pinned"
  end

  def self.schema_sql(_schema = nil)
    <<~SQL
      CREATE OR REPLACE TRIGGER #{organization_trigger_name}
        BEFORE UPDATE OF organization_id ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();
    SQL
  end

  def self.drop_sql(schema)
    "DROP TRIGGER IF EXISTS #{organization_trigger_name} ON #{PG::Connection.quote_ident(schema)}.#{TABLE};"
  end
end
