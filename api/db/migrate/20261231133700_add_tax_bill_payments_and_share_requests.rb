# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_return_consent_guards"
require_relative "support/tax_bill_sharing_guards"

# p2.57: a Tax client's bill, its payments, and sharing a profile.
#
# - tax_return_payments: one row per payment recorded on a return.
#   tax_returns.amount_paid_cents stays the whole total, so every reader of it
#   (balances, lists, the move from the old Tax app and its parity report)
#   works as before. What the total holds beyond these rows is "Paid before".
#   Every existing return starts with no rows, so all it was paid is "Paid
#   before" and nothing is counted twice.
# - tax_portal_share_requests: whom a client asked to share with, beside the
#   signed consent. The email is never part of the signed text or its hash.
# - tax_returns.bill_shared (off) and bill_due_on, and
#   tax_practice_settings.payment_instructions: the portal's "Your bill".
# - tax_return_consents.paper_on_file: a paper consent kept in the firm's own
#   file instead of a scan in the vault. One of the two is always required.
# - invoice_payments.request_key: one per opened payment form, so a resend after
#   a lost answer never records the money twice. Optional: rows and callers
#   without one work as before.
#
# Both tables are isolated Tax tables (RLS_TAX_PROTECTED_TABLES) with ENABLE +
# FORCE ROW LEVEL SECURITY installed here. A portal session never reads
# tax_return_payments; it reads and inserts tax_portal_share_requests only
# under RLS_TAX_POLICY_OPTIONS. Guards: TaxBillSharingGuards, also installed by
# DatabaseIntegrity.
class AddTaxBillPaymentsAndShareRequests < ActiveRecord::Migration[8.1]
  PAYMENTS = TaxBillSharingGuards::PAYMENTS
  SHARE_REQUESTS = TaxBillSharingGuards::SHARE_REQUESTS
  CONSENTS = TaxReturnConsentGuards::TABLE
  METHODS = %w[cash check card other].freeze
  RELATIONSHIPS = %w[spouse child parent relative friend advisor business_owner other].freeze
  EVIDENCE_CHECK = "tax_return_consents_offline_evidence_check"
  PAPER_CHECK = "tax_return_consents_paper_on_file_check"
  INVOICE_PAYMENTS = "invoice_payments"
  INVOICE_KEY_CHECK = "check_invoice_payments_request_key"
  INVOICE_KEY_INDEX = "idx_invoice_payments_request_key"
  MAX_CENTS = 99_999_999_999

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_payments
    create_share_requests

    add_column :tax_returns, :bill_shared, :boolean, null: false, default: false
    add_column :tax_returns, :bill_due_on, :date
    add_column :tax_practice_settings, :payment_instructions, :text
    add_check_constraint :tax_practice_settings, "payment_instructions IS NULL OR char_length(payment_instructions) <= 1000",
      name: "tax_practice_settings_payment_instructions_length"

    add_column CONSENTS, TaxReturnConsentGuards::PAPER_COLUMN, :boolean, null: false, default: false
    remove_check_constraint CONSENTS, name: EVIDENCE_CHECK
    add_check_constraint CONSENTS,
      "signature_method <> 'staff_offline' OR signature_evidence_document_id IS NOT NULL OR paper_on_file", name: EVIDENCE_CHECK
    add_check_constraint CONSENTS,
      "NOT paper_on_file OR (signature_method = 'staff_offline' AND signature_evidence_document_id IS NULL)", name: PAPER_CHECK
    execute TaxReturnConsentGuards.schema_sql(current_schema, include_rendered_text: true, include_paper_on_file: true)

    add_column INVOICE_PAYMENTS, :request_key, :string
    add_check_constraint INVOICE_PAYMENTS, "request_key IS NULL OR request_key ~ '^[0-9a-f]{32}$'", name: INVOICE_KEY_CHECK
    add_index INVOICE_PAYMENTS, %i[invoice_id request_key], unique: true, where: "request_key IS NOT NULL", name: INVOICE_KEY_INDEX

    execute TaxBillSharingGuards.schema_sql(current_schema)
    [ PAYMENTS, SHARE_REQUESTS ].each { |table| RlsDatabase.install_tax_policy!(connection, table) }
  end

  # Refuses to lose recorded money or a consent whose only evidence is the
  # firm's paper file. The tables are locked before they are checked, so nothing
  # can be recorded between the check and the drop. A request_key only guards a
  # resend, so losing it loses no money.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE #{[ PAYMENTS, SHARE_REQUESTS, CONSENTS, INVOICE_PAYMENTS ].join(', ')} IN ACCESS EXCLUSIVE MODE"
    TenantScope.as_tax_system(reason: "Check what p2.57's rollback would lose", actor: "migration") do
      lost = [ PAYMENTS, SHARE_REQUESTS ].select { |table| select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      lost << "#{CONSENTS}.paper_on_file" if select_value("SELECT EXISTS (SELECT 1 FROM #{CONSENTS} WHERE paper_on_file)")
      raise ActiveRecord::IrreversibleMigration, "#{lost.join(', ')} hold rows this rollback would lose" if lost.any?
    end

    execute TaxBillSharingGuards.drop_sql(current_schema)
    execute TaxReturnConsentGuards.schema_sql(current_schema, include_rendered_text: true)
    remove_check_constraint CONSENTS, name: PAPER_CHECK
    remove_check_constraint CONSENTS, name: EVIDENCE_CHECK
    remove_column CONSENTS, TaxReturnConsentGuards::PAPER_COLUMN
    add_check_constraint CONSENTS, "signature_method <> 'staff_offline' OR signature_evidence_document_id IS NOT NULL",
      name: EVIDENCE_CHECK

    remove_index INVOICE_PAYMENTS, name: INVOICE_KEY_INDEX
    remove_check_constraint INVOICE_PAYMENTS, name: INVOICE_KEY_CHECK
    remove_column INVOICE_PAYMENTS, :request_key

    remove_check_constraint :tax_practice_settings, name: "tax_practice_settings_payment_instructions_length"
    remove_column :tax_practice_settings, :payment_instructions
    remove_column :tax_returns, :bill_due_on
    remove_column :tax_returns, :bill_shared
    drop_table SHARE_REQUESTS
    drop_table PAYMENTS
  end

  private

  def create_payments
    create_table PAYMENTS do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :tax_client_id, null: false
      t.bigint :tax_return_id, null: false
      t.bigint :amount_cents, null: false
      t.date :received_on, null: false
      t.string :payment_method, null: false
      t.string :reference
      t.text :note
      # One per opened form, so a retried save never records the money twice.
      t.string :request_key, null: false
      t.bigint :recorded_by_id, null: false
      t.timestamptz :removed_at
      t.bigint :removed_by_id
      t.string :removal_reason
      t.timestamps null: false

      t.check_constraint "amount_cents BETWEEN 1 AND #{MAX_CENTS}", name: "#{PAYMENTS}_amount_cents_check"
      t.check_constraint "received_on BETWEEN DATE '1990-01-01' AND DATE '2100-12-31'", name: "#{PAYMENTS}_received_on_check"
      t.check_constraint "payment_method IN (#{quoted(METHODS)})", name: "#{PAYMENTS}_payment_method_check"
      t.check_constraint "reference IS NULL OR char_length(btrim(reference)) BETWEEN 1 AND 100", name: "#{PAYMENTS}_reference_check"
      t.check_constraint "note IS NULL OR char_length(note) <= 500", name: "#{PAYMENTS}_note_length"
      t.check_constraint "request_key ~ '^[0-9a-f]{32}$'", name: "#{PAYMENTS}_request_key_check"
      t.check_constraint "(removed_at IS NULL) = (removed_by_id IS NULL) AND (removed_at IS NULL) = (removal_reason IS NULL)",
        name: "#{PAYMENTS}_removal_check"
      t.check_constraint "removal_reason IS NULL OR char_length(btrim(removal_reason)) BETWEEN 1 AND 500",
        name: "#{PAYMENTS}_removal_reason_check"
    end
    add_index PAYMENTS, %i[tax_return_id organization_id received_on], name: "idx_#{PAYMENTS}_return"
    add_index PAYMENTS, %i[organization_id request_key], unique: true, name: "idx_#{PAYMENTS}_request_key"
    add_index PAYMENTS, %i[tax_client_id organization_id], name: "idx_#{PAYMENTS}_client"
    add_foreign_key PAYMENTS, :tax_returns, column: %i[tax_return_id tax_client_id organization_id],
      primary_key: %i[id tax_client_id organization_id], name: "fk_#{PAYMENTS}_return_client_tenant", on_delete: :restrict
    add_foreign_key PAYMENTS, :users, column: :recorded_by_id, on_delete: :restrict
    add_foreign_key PAYMENTS, :users, column: :removed_by_id, on_delete: :restrict
  end

  def create_share_requests
    create_table SHARE_REQUESTS do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :tax_client_id, null: false
      t.bigint :tax_return_consent_id, null: false
      t.bigint :requested_by_link_id, null: false
      t.string :person_name, null: false
      t.string :email, null: false
      t.string :relationship, null: false
      t.string :status, null: false, default: "open"
      t.bigint :tax_client_account_link_id
      t.timestamptz :closed_at
      t.bigint :closed_by_id
      t.timestamps null: false

      t.check_constraint "char_length(btrim(person_name)) BETWEEN 1 AND 200", name: "#{SHARE_REQUESTS}_person_name_check"
      t.check_constraint "char_length(email) BETWEEN 3 AND 320 AND email = lower(btrim(email)) AND position('@' in email) > 1",
        name: "#{SHARE_REQUESTS}_email_check"
      t.check_constraint "relationship IN (#{quoted(RELATIONSHIPS)})", name: "#{SHARE_REQUESTS}_relationship_check"
      t.check_constraint "status IN ('open', 'invited', 'dismissed')", name: "#{SHARE_REQUESTS}_status_check"
      t.check_constraint "(status = 'open') = (closed_at IS NULL) AND (status = 'open') = (closed_by_id IS NULL) " \
        "AND (status = 'invited') = (tax_client_account_link_id IS NOT NULL)", name: "#{SHARE_REQUESTS}_closed_check"
    end
    add_index SHARE_REQUESTS, %i[tax_return_consent_id tax_client_id organization_id], unique: true, name: "idx_#{SHARE_REQUESTS}_consent"
    add_index SHARE_REQUESTS, %i[organization_id created_at], where: "status = 'open'", name: "idx_#{SHARE_REQUESTS}_open"
    add_index SHARE_REQUESTS, %i[tax_client_id organization_id], name: "idx_#{SHARE_REQUESTS}_client"
    add_foreign_key SHARE_REQUESTS, :tax_return_consents, column: %i[tax_return_consent_id tax_client_id organization_id],
      primary_key: %i[id tax_client_id organization_id], name: "fk_#{SHARE_REQUESTS}_consent_client_tenant", on_delete: :restrict
    { requested_by_link_id: "requested_by_link", tax_client_account_link_id: "invited_link" }.each do |column, name|
      add_foreign_key SHARE_REQUESTS, :tax_client_account_links, column: [ column, :organization_id ],
        primary_key: %i[id organization_id], name: "fk_#{SHARE_REQUESTS}_#{name}_tenant", on_delete: :restrict
    end
    add_foreign_key SHARE_REQUESTS, :users, column: :closed_by_id, on_delete: :restrict
  end

  def current_schema
    select_value("SELECT current_schema()")
  end

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(", ")
  end
end
