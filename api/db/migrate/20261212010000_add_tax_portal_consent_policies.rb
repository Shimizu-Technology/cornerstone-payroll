# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_return_consent_guards"

# Phase 3 slice p3.04 (#985): Tax Client Portal row level security for §7216
# consents, so a portal session (TenantScope.with_tax_portal) reads, e-signs
# and revokes its own client's consents at the database layer and reads its
# organization's non-draft consent templates. Every other organization's or
# client's row stays invisible to it, and TaxReturnConsentGuards' portal
# e-sign rule applies. The portal's own client and published returns were
# opened by 20261212000000 (p3.03, #984); this migration never touches them,
# up or down.
#
# It also adds tax_return_consents.rendered_disclosure_text: the exact text a
# taxpayer e-signed in the portal, kept so a later firm or client rename never
# loses their signed copy. It is nullable (staff consents were signed on
# paper), set only on a portal_esign consent, immutable like every other term,
# and on INSERT its SHA-256 must equal disclosure_text_sha256.
#
# install_tax_policy! drops and recreates a table's Tax policies. Down
# reinstalls these two tables' staff and Tax system policies only.
class AddTaxPortalConsentPolicies < ActiveRecord::Migration[8.1]
  CONSENTS = TaxReturnConsentGuards::TABLE
  RENDERED_TEXT_CHECK = "tax_return_consents_rendered_disclosure_text_check"
  PORTAL_OPTIONS = {
    "tax_return_consents" => {
      portal: { client_column: "tax_client_id", commands: %i[select insert update] }
    },
    "tax_compliance_templates" => {
      portal: { organization_wide: true, condition: "status <> 'draft'" }
    }
  }.freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column CONSENTS, :rendered_disclosure_text, :text
    add_check_constraint CONSENTS,
      "rendered_disclosure_text IS NULL OR (signature_method = 'portal_esign' " \
      "AND char_length(rendered_disclosure_text) BETWEEN 1 AND 100000)",
      name: RENDERED_TEXT_CHECK
    execute TaxReturnConsentGuards.schema_sql(current_schema, include_rendered_text: true)
    PORTAL_OPTIONS.each { |table, options| RlsDatabase.install_tax_policy!(connection, table, **options) }
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    PORTAL_OPTIONS.each_key { |table| RlsDatabase.install_tax_policy!(connection, table, staff: :all) }
    execute TaxReturnConsentGuards.schema_sql(current_schema)
    remove_check_constraint CONSENTS, name: RENDERED_TEXT_CHECK
    remove_column CONSENTS, :rendered_disclosure_text
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end
end
