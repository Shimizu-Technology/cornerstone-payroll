# frozen_string_literal: true

require_relative "support/books_export_guards"

# Books step 1, part C: QuickBooks Online (CSV) and QuickBooks Desktop (IIF)
# file exports for signed payroll accounting entries.
#
# Four directly company-protected tables under the standard company RLS policy:
# - books_export_settings: remembers the client's chosen QuickBooks edition.
# - books_journal_numbers: assigns one stable, short, unique per-client journal
#   number (e.g. PR-0001) to each signed entry, kept forever so QuickBooks Online
#   can warn on a duplicate journal number (when enabled) and staff can match
#   exported files back to Cornerstone.
# - books_export_batches: records every download (who, when, edition, totals,
#   and SHA-256 fingerprint of the file and each part).
# - books_export_batch_entries: records which signed entries went into each
#   download, enforces at most one initial (re_export = false) sent download per
#   signed entry, and tracks per-entry outcomes (downloaded, imported, refused,
#   never_arrived, or not_sent when the server aborted before sending any file)
#   so partial failures can be retried with only the missing entries.
class CreateBooksExports < ActiveRecord::Migration[8.1]
  TABLES = %i[
    books_export_settings
    books_journal_numbers
    books_export_batches
    books_export_batch_entries
  ].freeze
  EDITIONS = %w[quickbooks_online quickbooks_desktop].freeze
  IMPORT_STATUSES = %w[downloaded imported refused never_arrived not_sent].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :books_export_settings do |t|
      t.bigint :company_id, null: false
      t.string :edition, null: false, limit: 30, default: "quickbooks_online"
      t.bigint :updated_by_user_id, null: false
      t.timestamps null: false

      t.index :company_id, unique: true, name: "idx_books_export_settings_company"
      t.index :updated_by_user_id, name: "idx_books_export_settings_updated_by"

      t.check_constraint "edition IN (#{quoted(EDITIONS)})", name: "books_export_settings_edition_check"
    end

    create_table :books_journal_numbers do |t|
      t.bigint :company_id, null: false
      t.bigint :signed_entry_id, null: false
      t.integer :sequence_number, null: false
      t.string :journal_number, null: false, limit: 11
      t.datetime :created_at, null: false

      t.index %i[company_id signed_entry_id], unique: true, name: "idx_books_journal_numbers_entry"
      t.index %i[company_id sequence_number], unique: true, name: "idx_books_journal_numbers_sequence"
      t.index %i[company_id journal_number], unique: true, name: "idx_books_journal_numbers_number"

      t.check_constraint "sequence_number >= 1", name: "books_journal_numbers_sequence_check"
      t.check_constraint "journal_number ~ '^[A-Z]{2,3}-[0-9]{4,7}$'", name: "books_journal_numbers_format_check"
    end

    create_table :books_export_batches do |t|
      t.bigint :company_id, null: false
      t.string :edition, null: false, limit: 30
      t.string :filename, null: false, limit: 255
      t.integer :file_count, null: false
      t.integer :row_count, null: false
      t.integer :entry_count, null: false
      t.bigint :debit_cents, null: false
      t.bigint :credit_cents, null: false
      t.string :file_fingerprint, null: false, limit: 64
      t.jsonb :file_fingerprints, null: false, default: []
      t.bigint :downloaded_by_user_id, null: false
      t.string :downloaded_by_name, null: false
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: "idx_books_export_batches_tenant_key"
      t.index %i[company_id created_at id], name: "idx_books_export_batches_company_recent"
      t.index :downloaded_by_user_id, name: "idx_books_export_batches_downloaded_by"

      t.check_constraint "edition IN (#{quoted(EDITIONS)})", name: "books_export_batches_edition_check"
      t.check_constraint "file_count >= 1 AND row_count >= 2 AND entry_count >= 1", name: "books_export_batches_counts_check"
      t.check_constraint "debit_cents = credit_cents AND debit_cents > 0", name: "books_export_batches_balance_check"
      t.check_constraint "file_fingerprint ~ '^[0-9a-f]{64}$'", name: "books_export_batches_fingerprint_check"
      t.check_constraint "jsonb_typeof(file_fingerprints) = 'array' AND jsonb_array_length(file_fingerprints) >= 1",
        name: "books_export_batches_files_check"
    end

    create_table :books_export_batch_entries do |t|
      t.bigint :company_id, null: false
      t.bigint :export_batch_id, null: false
      t.bigint :signed_entry_id, null: false
      t.string :journal_number, null: false, limit: 11
      t.integer :part_index, null: false, default: 1
      t.integer :row_count, null: false
      t.bigint :debit_cents, null: false
      t.bigint :credit_cents, null: false
      t.boolean :re_export, null: false, default: false
      t.string :re_export_reason, limit: 200
      t.string :import_status, null: false, limit: 20, default: "downloaded"
      t.string :import_note, limit: 500
      t.bigint :import_status_updated_by_user_id
      t.string :import_status_updated_by_name
      t.datetime :import_status_updated_at
      t.datetime :created_at, null: false

      t.index %i[export_batch_id signed_entry_id], unique: true, name: "idx_books_export_batch_entries_batch_entry"
      # At most one non-re-export sent download per signed entry, so two people
      # downloading at once can never both take the same entry as new while an
      # aborted (not_sent) batch does not block the real first download.
      t.index %i[company_id signed_entry_id], unique: true, where: "re_export = false AND import_status <> 'not_sent'", name: "idx_books_export_batch_entries_first_new"
      t.index %i[company_id signed_entry_id id], name: "idx_books_export_batch_entries_history"
      t.index %i[export_batch_id company_id], name: "idx_books_export_batch_entries_batch_tenant"
      t.index :import_status_updated_by_user_id, where: "import_status_updated_by_user_id IS NOT NULL",
        name: "idx_books_export_batch_entries_updated_by"

      t.check_constraint "journal_number ~ '^[A-Z]{2,3}-[0-9]{4,7}$'", name: "books_export_batch_entries_journal_check"
      t.check_constraint "part_index >= 1 AND row_count >= 2", name: "books_export_batch_entries_counts_check"
      t.check_constraint "debit_cents = credit_cents AND debit_cents > 0", name: "books_export_batch_entries_balance_check"
      t.check_constraint "import_status IN (#{quoted(IMPORT_STATUSES)})", name: "books_export_batch_entries_status_check"
      t.check_constraint "(import_status = 'downloaded') = (import_status_updated_at IS NULL)",
        name: "books_export_batch_entries_status_time_check"
      t.check_constraint "(import_status_updated_at IS NULL) = (import_status_updated_by_user_id IS NULL)",
        name: "books_export_batch_entries_status_actor_check"
    end

    add_foreign_key :books_export_settings, :companies, on_delete: :restrict
    add_foreign_key :books_export_settings, :users, column: :updated_by_user_id, name: "fk_books_export_settings_updated_by", on_delete: :restrict

    add_foreign_key :books_journal_numbers, :companies, on_delete: :restrict
    add_foreign_key :books_journal_numbers, :books_signed_entries, column: %i[signed_entry_id company_id], primary_key: %i[id company_id],
      name: "fk_books_journal_numbers_entry", on_delete: :restrict

    add_foreign_key :books_export_batches, :companies, on_delete: :restrict
    add_foreign_key :books_export_batches, :users, column: :downloaded_by_user_id, name: "fk_books_export_batches_downloaded_by", on_delete: :restrict

    add_foreign_key :books_export_batch_entries, :companies, on_delete: :restrict
    add_foreign_key :books_export_batch_entries, :books_export_batches, column: %i[export_batch_id company_id], primary_key: %i[id company_id],
      name: "fk_books_export_batch_entries_batch", on_delete: :restrict
    add_foreign_key :books_export_batch_entries, :books_signed_entries, column: %i[signed_entry_id company_id], primary_key: %i[id company_id],
      name: "fk_books_export_batch_entries_entry", on_delete: :restrict
    add_foreign_key :books_export_batch_entries, :users, column: :import_status_updated_by_user_id,
      name: "fk_books_export_batch_entries_updated_by", on_delete: :restrict

    execute BooksExportGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM books_export_batches) OR EXISTS (SELECT 1 FROM books_journal_numbers)")
      raise ActiveRecord::IrreversibleMigration, "Books export history must be kept. Switch the module off and roll back the application code instead."
    end

    TABLES.reverse_each { |table| drop_table table }
    BooksExportGuards::FUNCTION_NAMES.each { |name| execute "DROP FUNCTION IF EXISTS #{name}()" }
  end

  private

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(", ")
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
