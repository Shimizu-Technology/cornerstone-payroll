# frozen_string_literal: true

require_relative "support/isolated_tax_rls_runtime_functions"
require_relative "support/tax_client_master_guards"
require_relative "support/tax_client_portal_guards"

# Phase 3 slice p3.02 (#983): cross-org Tax Client Portal account links,
# single-use invite lookup, and cross-org workspace lookup functions.
#
# tax_client_account_links is an isolated Tax RLS table (RLS_TAX_PROTECTED_TABLES,
# never Payroll PROTECTED_TABLES) with ENABLE + FORCE ROW LEVEL SECURITY installed
# unconditionally here and organization_id pinned by refuse_tax_organization_change.
class AddTaxClientAccountLinksAndPortalAuth < ActiveRecord::Migration[8.1]
  TABLE = TaxClientPortalGuards::TABLE
  RELATIONSHIPS = %w[self spouse parent authorized_representative business_owner].freeze
  STATUSES = %w[invited active revoked].freeze
  NON_SELF_AUTHORIZATION_BASES = %w[
    joint_return_spouse form_2848_poa form_8821 entity_officer sec_7216_disclosure_consent
  ].freeze
  AUTHORIZATION_BASES = ([ "self" ] + NON_SELF_AUTHORIZATION_BASES).freeze
  NOTIFICATION_PREFERENCES = %w[email none].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    # Composite key enabling a portal link's tax_return_consent_id FK to pin
    # both organization_id and tax_client_id at the database layer.
    add_index :tax_return_consents, %i[id tax_client_id organization_id], unique: true,
      name: "idx_tax_return_consents_client_tenant_key"

    create_table TABLE do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :tax_client_id, null: false
      t.bigint :user_id
      t.string :relationship, null: false
      t.string :status, null: false, default: "invited"
      t.string :authorization_basis
      t.bigint :tax_return_consent_id
      t.bigint :authority_document_id
      t.text :authorization_notes
      t.string :invite_token_digest
      t.timestamptz :invite_expires_at
      t.bigint :invited_by_id
      t.string :invited_email
      t.timestamptz :accepted_at
      t.timestamptz :revoked_at
      t.bigint :revoked_by_id
      t.string :revocation_reason
      t.string :notification_preference, null: false, default: "email"
      t.timestamps null: false

      t.check_constraint "relationship IN (#{quoted(RELATIONSHIPS)})",
        name: "#{TABLE}_relationship_check"
      t.check_constraint "status IN (#{quoted(STATUSES)})",
        name: "#{TABLE}_status_check"
      t.check_constraint "authorization_basis IS NULL OR authorization_basis IN (#{quoted(AUTHORIZATION_BASES)})",
        name: "#{TABLE}_authorization_basis_check"
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_relationship_basis_alignment_check"
        (relationship = 'self' AND (authorization_basis IS NULL OR authorization_basis = 'self'))
        OR (relationship <> 'self' AND (authorization_basis IS NULL OR authorization_basis <> 'self'))
      SQL
      # Non-self links cannot be active without a recorded non-self authorization basis.
      # Explicitly require authorization_basis IS NOT NULL so SQL NULL three-valued logic
      # cannot let an active non-self row with NULL authorization_basis pass the CHECK.
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_non_self_active_basis_check"
        status <> 'active'
        OR relationship = 'self'
        OR (authorization_basis IS NOT NULL AND authorization_basis IN (#{quoted(NON_SELF_AUTHORIZATION_BASES)}))
      SQL
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_sec_7216_consent_active_check"
        status <> 'active'
        OR authorization_basis IS DISTINCT FROM 'sec_7216_disclosure_consent'
        OR tax_return_consent_id IS NOT NULL
      SQL
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_lifecycle_check"
        (status = 'invited' AND user_id IS NULL AND accepted_at IS NULL AND revoked_at IS NULL
          AND revoked_by_id IS NULL AND revocation_reason IS NULL)
        OR (status = 'active' AND user_id IS NOT NULL AND accepted_at IS NOT NULL AND revoked_at IS NULL
          AND revoked_by_id IS NULL AND revocation_reason IS NULL AND invite_token_digest IS NULL
          AND invite_expires_at IS NULL)
        OR (status = 'revoked' AND revoked_at IS NOT NULL AND invite_token_digest IS NULL
          AND invite_expires_at IS NULL)
      SQL
      t.check_constraint "(invite_token_digest IS NULL) = (invite_expires_at IS NULL)",
        name: "#{TABLE}_invite_token_pair_check"
      t.check_constraint "invite_token_digest IS NULL OR invite_token_digest ~ '^[0-9a-f]{64}$'",
        name: "#{TABLE}_invite_token_digest_check"
      t.check_constraint "notification_preference IN (#{quoted(NOTIFICATION_PREFERENCES)})",
        name: "#{TABLE}_notification_preference_check"
      t.check_constraint "invited_email IS NULL OR (char_length(btrim(invited_email)) BETWEEN 1 AND 320)",
        name: "#{TABLE}_invited_email_check"
      t.check_constraint "revocation_reason IS NULL OR char_length(revocation_reason) <= 500",
        name: "#{TABLE}_revocation_reason_check"
      t.check_constraint "authorization_notes IS NULL OR char_length(authorization_notes) <= 2000",
        name: "#{TABLE}_authorization_notes_check"
    end

    add_index TABLE, %i[id organization_id], unique: true, name: "idx_#{TABLE}_tenant_key"
    add_index TABLE, %i[organization_id tax_client_id user_id], unique: true,
      where: "status = 'active' AND user_id IS NOT NULL",
      name: "idx_#{TABLE}_active_user_client"
    add_index TABLE, :invite_token_digest, unique: true,
      where: "invite_token_digest IS NOT NULL",
      name: "idx_#{TABLE}_invite_token_digest"
    add_index TABLE, %i[user_id status organization_id],
      where: "user_id IS NOT NULL",
      name: "idx_#{TABLE}_user_status"
    add_index TABLE, %i[organization_id tax_client_id status],
      name: "idx_#{TABLE}_org_client_status"
    add_index TABLE, %i[tax_return_consent_id organization_id],
      where: "tax_return_consent_id IS NOT NULL",
      name: "idx_#{TABLE}_consent"
    add_index TABLE, %i[authority_document_id organization_id],
      where: "authority_document_id IS NOT NULL",
      name: "idx_#{TABLE}_authority_document"
    add_index TABLE, :invited_by_id, where: "invited_by_id IS NOT NULL", name: "idx_#{TABLE}_invited_by"
    add_index TABLE, :revoked_by_id, where: "revoked_by_id IS NOT NULL", name: "idx_#{TABLE}_revoked_by"

    add_foreign_key TABLE, :tax_clients, column: %i[tax_client_id organization_id],
      primary_key: %i[id organization_id], name: "fk_#{TABLE}_tax_client_tenant", on_delete: :restrict
    add_foreign_key TABLE, :tax_return_consents, column: %i[tax_return_consent_id tax_client_id organization_id],
      primary_key: %i[id tax_client_id organization_id], name: "fk_#{TABLE}_consent_client_tenant", on_delete: :restrict
    add_foreign_key TABLE, :tax_return_documents, column: %i[authority_document_id tax_client_id organization_id],
      primary_key: %i[id tax_client_id organization_id], name: "fk_#{TABLE}_authority_document_client_tenant",
      on_delete: :restrict
    # Cross-org users may belong to any organization, so user FKs are not tenant-scoped.
    { user_id: "user", invited_by_id: "invited_by", revoked_by_id: "revoked_by" }.each do |column, name|
      add_foreign_key TABLE, :users, column: column, name: "fk_#{TABLE}_#{name}", on_delete: :restrict
    end

    # RLS_TAX_POLICY_OPTIONS now gives this table a portal UPDATE policy on
    # app_try_tax_portal_link_id(), which 20261212000000 first created. Create
    # the readers here too (CREATE OR REPLACE, idempotent) so a database
    # migrating in order doesn't fail on the missing function.
    execute IsolatedTaxRlsRuntimeFunctions.guc_readers_sql
    RlsDatabase.install_tax_policy!(connection, TABLE)
    execute TaxClientPortalGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxClientPortalGuards.drop_sql(current_schema)
    drop_table TABLE
    remove_index :tax_return_consents, name: "idx_tax_return_consents_client_tenant_key"
  end

  private

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(", ")
  end

  def current_schema
    select_value("SELECT current_schema()")
  end
end
