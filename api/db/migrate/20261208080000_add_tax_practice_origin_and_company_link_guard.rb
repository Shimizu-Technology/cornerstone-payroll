# frozen_string_literal: true

require_relative "support/invoice_tax_practice_origin_guards"

# Phase 2 build-ahead (#976): §7216-safe Invoice Center links. Additive and
# reversible, and no new row-level-security table: invoices and
# invoice_recipients stay RLS-exempt Payroll tables and tax_returns stays in
# RLS_TAX_PROTECTED_TABLES.
#
# - invoices.tax_practice_origin and invoice_recipients.tax_practice_origin
#   (default false): true on an invoice or recipient a Tax return created.
#   Every existing row is false and behaves as before.
# - tax_returns.linked_invoice_id: the return's optional Invoice Center
#   invoice, pinned to the return's organization by a composite foreign key,
#   and linked from at most one return.
# - InvoiceTaxPracticeOriginGuards: the tag never changes, no live recurrence
#   or send schedule on a tagged invoice or recipient, a tagged recipient is
#   billed only on a tagged invoice, and a return links only to a tagged
#   invoice.
#
# company_has_tax_or_website_links(bigint), which
# OrganizationCompanyTransfer#blockers calls, shipped with the Tax Client
# Master (#971) and is already registered.
class AddTaxPracticeOriginAndCompanyLinkGuard < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :invoices, :tax_practice_origin, :boolean, default: false, null: false
    add_column :invoice_recipients, :tax_practice_origin, :boolean, default: false, null: false
    # Tagged rows are few; the partial indexes serve the exclusion checks.
    add_index :invoices, :id, where: "tax_practice_origin", name: "idx_invoices_tax_practice_origin"
    add_index :invoice_recipients, :id, where: "tax_practice_origin", name: "idx_invoice_recipients_tax_practice_origin"
    # The (id, organization_id) key a return's linked invoice points at.
    add_index :invoices, %i[id organization_id], unique: true, name: "idx_invoices_tenant_key"

    add_column :tax_returns, :linked_invoice_id, :bigint
    add_index :tax_returns, :linked_invoice_id, unique: true, where: "linked_invoice_id IS NOT NULL",
      name: "idx_tax_returns_linked_invoice"
    add_foreign_key :tax_returns, :invoices, column: %i[linked_invoice_id organization_id],
      primary_key: %i[id organization_id], name: "fk_tax_returns_linked_invoice_tenant", on_delete: :restrict

    execute InvoiceTaxPracticeOriginGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute InvoiceTaxPracticeOriginGuards.drop_sql(current_schema)

    remove_foreign_key :tax_returns, name: "fk_tax_returns_linked_invoice_tenant"
    remove_index :tax_returns, name: "idx_tax_returns_linked_invoice"
    remove_column :tax_returns, :linked_invoice_id

    remove_index :invoices, name: "idx_invoices_tenant_key"
    remove_index :invoice_recipients, name: "idx_invoice_recipients_tax_practice_origin"
    remove_index :invoices, name: "idx_invoices_tax_practice_origin"
    remove_column :invoice_recipients, :tax_practice_origin
    remove_column :invoices, :tax_practice_origin
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end
end
