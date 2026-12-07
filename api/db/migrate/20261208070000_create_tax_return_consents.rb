# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_return_consent_guards"

# Phase 2 build-ahead (#974): the structured IRS §7216 consent engine. One
# isolated Tax table, organization_id NOT NULL, row level security enabled
# and forced here with the Tax staff and Tax system policies, never a Payroll
# protected table.
#
# Each row is one taxpayer consent of one kind: a Use consent or a Disclosure
# consent, never both (26 CFR §301.7216-3). A Disclosure consent names its
# recipient and a Use consent has none; each purpose has exactly one kind. A
# staff-entered (offline) consent points at the signed document in the Tax
# Documents Vault; a portal e-signed consent carries the signer's user, IP
# hash and user agent. Every consent records the disclosure version and the
# SHA-256 of its text, when it was signed, when and how the taxpayer got a
# copy, and when it expires (one year after signing unless the taxpayer
# specified otherwise). TaxReturnConsentGuards keeps the terms immutable,
# allows revocation once, never deletes a row (payroll_app, where it exists,
# holds no DELETE on the table), and requires an active payroll_entity_link
# Use consent before a business client links to a Payroll company.
class CreateTaxReturnConsents < ActiveRecord::Migration[8.1]
  TABLE = TaxReturnConsentGuards::TABLE
  KINDS = %w[use disclosure].freeze
  USE_PURPOSES = %w[payroll_entity_link advisory_cross_service].freeze
  DISCLOSURE_PURPOSES = %w[third_party_disclosure portal_third_party_access].freeze
  SIGNATURE_METHODS = %w[staff_offline portal_esign].freeze
  COPY_DELIVERY_CHANNELS = %w[email portal in_person mail].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    # The (id, tax_client_id, organization_id) key a consent's signed-document
    # foreign key points at.
    add_index :tax_return_documents, %i[id tax_client_id organization_id], unique: true,
      name: "idx_tax_return_documents_client_tenant_key"

    create_table TABLE do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :tax_client_id, null: false
      t.bigint :tax_return_id
      t.integer :tax_year
      t.string :consent_kind, null: false
      t.string :purpose_key, null: false
      t.string :recipient_name
      t.string :disclosure_version, null: false
      t.string :disclosure_text_sha256, null: false
      t.string :signature_method, null: false
      t.string :signer_name, null: false
      t.bigint :signer_user_id
      t.string :signer_ip_hash
      t.string :signer_user_agent
      t.bigint :signature_evidence_document_id
      t.timestamptz :granted_at, null: false
      t.timestamptz :expires_at, null: false
      t.timestamptz :copy_delivered_at, null: false
      t.string :copy_delivery_channel, null: false
      t.bigint :created_by_id
      t.timestamptz :revoked_at
      t.bigint :revoked_by_id
      t.string :revocation_reason
      t.timestamps null: false

      t.check_constraint "consent_kind IN (#{quoted(KINDS)})", name: "#{TABLE}_consent_kind_check"
      t.check_constraint "purpose_key IN (#{quoted(USE_PURPOSES + DISCLOSURE_PURPOSES)})", name: "#{TABLE}_purpose_key_check"
      # One kind per purpose, so a Disclosure consent never stands in for a
      # Use consent or the other way round.
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_purpose_kind_check"
        (consent_kind = 'use' AND purpose_key IN (#{quoted(USE_PURPOSES)}))
        OR (consent_kind = 'disclosure' AND purpose_key IN (#{quoted(DISCLOSURE_PURPOSES)}))
      SQL
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_recipient_check"
        (consent_kind = 'disclosure' AND recipient_name IS NOT NULL AND char_length(btrim(recipient_name)) BETWEEN 1 AND 200)
        OR (consent_kind = 'use' AND recipient_name IS NULL)
      SQL
      t.check_constraint "signature_method IN (#{quoted(SIGNATURE_METHODS)})", name: "#{TABLE}_signature_method_check"
      t.check_constraint "signature_method <> 'staff_offline' OR signature_evidence_document_id IS NOT NULL",
        name: "#{TABLE}_offline_evidence_check"
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_esign_evidence_check"
        signature_method <> 'portal_esign'
        OR (signer_user_id IS NOT NULL AND signer_ip_hash IS NOT NULL AND signer_user_agent IS NOT NULL)
      SQL
      t.check_constraint "char_length(btrim(signer_name)) BETWEEN 1 AND 200", name: "#{TABLE}_signer_name_check"
      t.check_constraint "char_length(btrim(disclosure_version)) BETWEEN 1 AND 50", name: "#{TABLE}_disclosure_version_check"
      t.check_constraint "disclosure_text_sha256 ~ '^[0-9a-f]{64}$'", name: "#{TABLE}_disclosure_text_sha256_check"
      t.check_constraint "signer_ip_hash IS NULL OR signer_ip_hash ~ '^[0-9a-f]{64}$'", name: "#{TABLE}_signer_ip_hash_check"
      t.check_constraint "signer_user_agent IS NULL OR char_length(signer_user_agent) BETWEEN 1 AND 500",
        name: "#{TABLE}_signer_user_agent_check"
      t.check_constraint "expires_at > granted_at", name: "#{TABLE}_expiry_check"
      t.check_constraint "copy_delivery_channel IN (#{quoted(COPY_DELIVERY_CHANNELS)})", name: "#{TABLE}_copy_delivery_channel_check"
      t.check_constraint "tax_year IS NULL OR tax_year BETWEEN 1990 AND 2100", name: "#{TABLE}_tax_year_check"
      # A return already fixes its year; a client-wide link consent has neither.
      t.check_constraint "tax_return_id IS NULL OR tax_year IS NULL", name: "#{TABLE}_scope_check"
      t.check_constraint "purpose_key <> 'payroll_entity_link' OR (tax_return_id IS NULL AND tax_year IS NULL)",
        name: "#{TABLE}_payroll_link_client_wide"
      t.check_constraint "revoked_at IS NOT NULL OR (revoked_by_id IS NULL AND revocation_reason IS NULL)",
        name: "#{TABLE}_revocation_check"
      t.check_constraint "revocation_reason IS NULL OR char_length(revocation_reason) <= 500",
        name: "#{TABLE}_revocation_reason_check"
    end
    add_index TABLE, %i[id organization_id], unique: true, name: "idx_#{TABLE}_tenant_key"
    # The guard's lookup: a client's unrevoked consents for one purpose.
    add_index TABLE, %i[organization_id tax_client_id purpose_key consent_kind expires_at], where: "revoked_at IS NULL",
      name: "idx_#{TABLE}_active_lookup"
    add_index TABLE, %i[tax_client_id organization_id id], name: "idx_#{TABLE}_client"
    add_index TABLE, %i[tax_return_id tax_client_id organization_id], where: "tax_return_id IS NOT NULL",
      name: "idx_#{TABLE}_return"
    add_index TABLE, %i[signature_evidence_document_id organization_id], where: "signature_evidence_document_id IS NOT NULL",
      name: "idx_#{TABLE}_evidence_document"
    add_index TABLE, :signer_user_id, where: "signer_user_id IS NOT NULL", name: "idx_#{TABLE}_signer_user"
    add_index TABLE, :created_by_id, where: "created_by_id IS NOT NULL", name: "idx_#{TABLE}_created_by"
    add_index TABLE, :revoked_by_id, where: "revoked_by_id IS NOT NULL", name: "idx_#{TABLE}_revoked_by"

    add_tenant_foreign_key :tax_clients, :tax_client_id
    add_tenant_foreign_key :tax_returns, :tax_return_id
    add_foreign_key TABLE, :tax_returns, column: %i[tax_return_id tax_client_id organization_id],
      primary_key: %i[id tax_client_id organization_id], name: "fk_#{TABLE}_tax_return_client_tenant", on_delete: :restrict
    add_foreign_key TABLE, :tax_return_documents, column: %i[signature_evidence_document_id tax_client_id organization_id],
      primary_key: %i[id tax_client_id organization_id], name: "fk_#{TABLE}_evidence_document_client_tenant",
      on_delete: :restrict
    # A portal signer may belong to another organization's login, and a
    # platform admin may record or revoke for an organization not their own.
    { signer_user_id: "signer_user", created_by_id: "created_by", revoked_by_id: "revoked_by" }.each do |column, name|
      add_foreign_key TABLE, :users, column: column, name: "fk_#{TABLE}_#{name}", on_delete: :restrict
    end

    RlsDatabase.install_tax_policy!(connection, TABLE)
    execute TaxReturnConsentGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxReturnConsentGuards.drop_sql(current_schema)
    drop_table TABLE
    remove_index :tax_return_documents, name: "idx_tax_return_documents_client_tenant_key"
  end

  private

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(", ")
  end

  def current_schema
    select_value("SELECT current_schema()")
  end

  def add_tenant_foreign_key(parent, column)
    add_foreign_key TABLE, parent, column: [ column, :organization_id ], primary_key: %i[id organization_id],
      name: "fk_#{TABLE}_#{column.to_s.delete_suffix('_id')}_tenant", on_delete: :restrict
  end
end
