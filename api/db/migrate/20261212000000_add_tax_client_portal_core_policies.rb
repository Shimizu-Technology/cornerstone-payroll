# frozen_string_literal: true

require_relative "support/isolated_tax_rls_runtime_functions"
require_relative "support/tax_client_master_guards"
require_relative "support/tax_client_portal_guards"
require_relative "support/tax_client_portal_core_guards"

# Phase 3 slice p3.03 (#984): the Tax Client Portal core API policies.
#
# Reinstalls the registered Tax policies (RlsTables::RLS_TAX_POLICY_OPTIONS)
# on five existing Tax tables so a portal session, under the real payroll_app
# role, can:
# - read its own client (tax_clients) and its published returns
#   (tax_returns.portal_visible) and its organization's active stages;
# - read its client_visible documents that scanned clean, plus its own portal
#   uploads in any scan state, and insert a pending portal upload only on a
#   published return that takes documents;
# - update only its acting link's notification_preference: the UPDATE policy
#   pins app.tax_portal_link_id (new app_try_tax_portal_link_id() reader) and
#   guard_tax_client_account_link_portal_update refuses any other column.
#
# Adds no table and no SECURITY DEFINER function (EXPECT_RLS=260, Tax=24,
# Website=6, ISO_FUNCS=10 unchanged).
class AddTaxClientPortalCorePolicies < ActiveRecord::Migration[8.1]
  TABLES = %w[tax_client_account_links tax_clients tax_returns tax_workflow_stages tax_return_documents].freeze
  READER = "app_try_tax_portal_link_id"
  # The policy options these tables had before this migration.
  PREVIOUS_POLICY_OPTIONS = {
    "tax_client_account_links" => {
      portal: { client_column: "tax_client_id", condition: "status = 'active'", commands: [ :select ] }
    },
    "tax_clients" => {},
    "tax_returns" => {},
    "tax_workflow_stages" => {},
    "tax_return_documents" => {
      portal: { client_column: "tax_client_id", visible_column: "client_visible",
                condition: "scan_status = 'clean' AND deleted_at IS NULL" }
    }
  }.freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute IsolatedTaxRlsRuntimeFunctions.guc_readers_sql
    TABLES.each { |table| RlsDatabase.install_tax_policy!(connection, table) }
    execute TaxClientPortalCoreGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxClientPortalCoreGuards.drop_sql(current_schema)
    PREVIOUS_POLICY_OPTIONS.each do |table, options|
      connection.execute(RlsDatabase.install_tax_policy_sql(current_schema, table, **options))
    end
    execute "DROP FUNCTION IF EXISTS #{PG::Connection.quote_ident(current_schema)}.#{READER}();"
  end
end
