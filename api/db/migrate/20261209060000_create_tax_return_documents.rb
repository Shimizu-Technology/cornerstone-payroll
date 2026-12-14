# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_return_document_guards"

# Phase 2 build-ahead (#973): the private Tax Documents Vault. One isolated
# Tax table, organization_id NOT NULL, row level security enabled and forced
# here with the Tax staff, Tax system and Tax portal policies, never a
# Payroll protected table.
#
# The portal policy shows a client only its own documents that staff marked
# client_visible, that scanned clean and that aren't deleted, so a staff
# draft (client_visible defaults to false) or an unscanned file is invisible
# to a portal session in SQL, whatever the application asks for.
#
# Files land in quarantine (quarantine_key) as pending and move to the vault
# (storage_key) only once scanned clean; the checks below pin each key to its
# own organization and return's storage namespace and keep a vault key off
# anything that isn't clean.
class CreateTaxReturnDocuments < ActiveRecord::Migration[8.1]
  TABLE = TaxReturnDocumentGuards::TABLE
  MAX_BYTES = 50 * 1024 * 1024
  CATEGORIES = %w[w2 1099 id prior_return draft_return final_return tax_notice organizer supporting_statement other].freeze
  SCAN_STATUSES = %w[not_scanned pending clean infected error].freeze
  UPLOAD_SOURCES = %w[staff portal public_intake legacy_import].freeze
  CONTENT_TYPES = %w[
    application/pdf image/png image/jpeg image/webp text/plain text/csv application/msword application/vnd.ms-excel
    application/vnd.openxmlformats-officedocument.wordprocessingml.document
    application/vnd.openxmlformats-officedocument.spreadsheetml.sheet
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    # The (id, tax_client_id, organization_id) key a document's three-column
    # foreign key points at.
    add_index :tax_returns, %i[id tax_client_id organization_id], unique: true, name: "idx_tax_returns_client_tenant_key"

    create_table TABLE do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :tax_client_id, null: false
      t.bigint :tax_return_id, null: false
      t.string :category, null: false, default: "other"
      t.string :filename, null: false
      t.string :content_type, null: false
      t.bigint :byte_size, null: false
      t.string :checksum_sha256, null: false
      t.string :description
      t.boolean :client_visible, null: false, default: false
      t.string :scan_status, null: false, default: "pending"
      t.timestamptz :scanned_at
      t.string :quarantine_key
      t.string :storage_key
      t.string :upload_source, null: false, default: "staff"
      t.bigint :uploaded_by_id
      t.string :legacy_uploaded_by_name
      t.timestamptz :deleted_at
      t.bigint :deleted_by_id
      t.timestamps null: false

      t.check_constraint "category IN (#{CATEGORIES.map { |value| "'#{value}'" }.join(', ')})", name: "#{TABLE}_category_check"
      t.check_constraint "scan_status IN (#{SCAN_STATUSES.map { |value| "'#{value}'" }.join(', ')})",
        name: "#{TABLE}_scan_status_check"
      t.check_constraint "upload_source IN (#{UPLOAD_SOURCES.map { |value| "'#{value}'" }.join(', ')})",
        name: "#{TABLE}_upload_source_check"
      t.check_constraint "content_type IN (#{CONTENT_TYPES.map { |value| "'#{value}'" }.join(', ')})",
        name: "#{TABLE}_content_type_check"
      t.check_constraint "byte_size BETWEEN 1 AND #{MAX_BYTES}", name: "#{TABLE}_byte_size_check"
      t.check_constraint "checksum_sha256 ~ '^[0-9a-f]{64}$'", name: "#{TABLE}_checksum_check"
      # A plain file name: no path, no control characters.
      t.check_constraint "char_length(btrim(filename)) BETWEEN 1 AND 255 AND filename !~ '[/\\\\[:cntrl:]]'",
        name: "#{TABLE}_filename_check"
      t.check_constraint "description IS NULL OR char_length(description) <= 500", name: "#{TABLE}_description_check"
      t.check_constraint "legacy_uploaded_by_name IS NULL OR char_length(legacy_uploaded_by_name) <= 200",
        name: "#{TABLE}_legacy_uploaded_by_name_check"
      { quarantine_key: "tax_quarantine", storage_key: "tax_vault" }.each do |column, prefix|
        t.check_constraint <<~SQL.squish, name: "#{TABLE}_#{column}_namespace"
          #{column} IS NULL OR (char_length(#{column}) <= 1024 AND #{column} !~ '(^|/)\\.\\.(/|$)'
            AND starts_with(#{column}, '#{prefix}/org/' || organization_id || '/tax_returns/' || tax_return_id || '/'))
        SQL
      end
      # Only a clean file is ever in the vault, and a live clean file is
      # always there, out of quarantine.
      t.check_constraint "storage_key IS NULL OR scan_status = 'clean'", name: "#{TABLE}_vault_only_clean"
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_clean_in_vault"
        deleted_at IS NOT NULL OR scan_status <> 'clean'
        OR (storage_key IS NOT NULL AND quarantine_key IS NULL AND scanned_at IS NOT NULL)
      SQL
      t.check_constraint "deleted_at IS NOT NULL OR scan_status <> 'pending' OR quarantine_key IS NOT NULL",
        name: "#{TABLE}_pending_in_quarantine"
      t.check_constraint "deleted_at IS NULL OR client_visible = false", name: "#{TABLE}_deleted_hidden"
      t.check_constraint "deleted_at IS NOT NULL OR deleted_by_id IS NULL", name: "#{TABLE}_deleted_by_with_deleted_at"
    end
    add_index TABLE, %i[id organization_id], unique: true, name: "idx_#{TABLE}_tenant_key"
    add_index TABLE, %i[organization_id tax_return_id id], name: "idx_#{TABLE}_org_return"
    add_index TABLE, %i[tax_client_id organization_id], name: "idx_#{TABLE}_client"
    add_index TABLE, %i[tax_return_id tax_client_id organization_id], name: "idx_#{TABLE}_return_client"
    add_index TABLE, :storage_key, unique: true, where: "storage_key IS NOT NULL", name: "idx_#{TABLE}_storage_key"
    add_index TABLE, :quarantine_key, unique: true, where: "quarantine_key IS NOT NULL", name: "idx_#{TABLE}_quarantine_key"
    # Keyset (id > last_id) enumeration of vault files for backup and export.
    add_index TABLE, :id, where: "scan_status = 'clean' AND deleted_at IS NULL", name: "idx_#{TABLE}_clean_cursor"
    add_index TABLE, %i[organization_id id], where: "scan_status = 'pending' AND deleted_at IS NULL",
      name: "idx_#{TABLE}_pending_scan"
    add_index TABLE, %i[uploaded_by_id organization_id], where: "uploaded_by_id IS NOT NULL", name: "idx_#{TABLE}_uploaded_by"
    add_index TABLE, %i[deleted_by_id organization_id], where: "deleted_by_id IS NOT NULL", name: "idx_#{TABLE}_deleted_by"

    add_tenant_foreign_key :tax_clients, :tax_client_id
    add_tenant_foreign_key :tax_returns, :tax_return_id
    add_foreign_key TABLE, :tax_returns, column: %i[tax_return_id tax_client_id organization_id],
      primary_key: %i[id tax_client_id organization_id], name: "fk_#{TABLE}_tax_return_client_tenant", on_delete: :restrict
    add_tenant_foreign_key :users, :uploaded_by_id
    add_tenant_foreign_key :users, :deleted_by_id

    RlsDatabase.install_tax_policy!(connection, TABLE)
    execute TaxReturnDocumentGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxReturnDocumentGuards.drop_sql(current_schema)
    drop_table TABLE
    remove_index :tax_returns, name: "idx_tax_returns_client_tenant_key"
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end

  def add_tenant_foreign_key(parent, column)
    add_foreign_key TABLE, parent, column: [ column, :organization_id ], primary_key: %i[id organization_id],
      name: "fk_#{TABLE}_#{column.to_s.delete_suffix('_id')}_tenant", on_delete: :restrict
  end
end
