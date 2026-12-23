# frozen_string_literal: true

require_relative "tax_client_master_guards"

# Database guard for tax_portal_invite_batches (portal invites at scale):
# refuse_tax_organization_change (from TaxClientMasterGuards) pins a batch's
# organization_id, whoever runs the update.
module TaxPortalInviteBatchGuards
  TABLE = "tax_portal_invite_batches"
  ORGANIZATION_TRIGGER_NAME = "#{TABLE}_organization_pinned".freeze

  def self.schema_sql(_schema = nil)
    <<~SQL
      CREATE OR REPLACE TRIGGER #{ORGANIZATION_TRIGGER_NAME}
        BEFORE UPDATE OF organization_id ON #{TABLE}
        FOR EACH ROW EXECUTE FUNCTION #{TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME}();
    SQL
  end
end
