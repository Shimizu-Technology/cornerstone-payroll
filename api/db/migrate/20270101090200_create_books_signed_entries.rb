# frozen_string_literal: true

require_relative "support/books_signed_entry_guards"

# Books step 1, part B1: the payroll entries a person signed, and what
# happened to each one afterwards.
#
# A signed entry holds its own copy of the lines, with each account's name and
# number as they were, the payroll record IDs behind every amount, the totals,
# and two fingerprints: one of the whole copy, one of the payroll part alone
# (to tell when payroll changed after signing). BooksSignedEntryGuards refuses
# every change and delete.
#
# pay_period_id has no foreign key on purpose: books never stop payroll from
# reopening or removing one of its own runs. The insert guard checks that the
# payroll belongs to the company.
#
# Two new tables under the standard company RLS policy.
class CreateBooksSignedEntries < ActiveRecord::Migration[8.1]
  TABLES = %i[books_signed_entries books_signed_entry_events].freeze
  KINDS = %w[payday paycheck_reversal payroll_void].freeze
  # 'exported' is reserved for the export file (part C). Nothing writes it yet.
  EVENT_TYPES = %w[withdrawn exported].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :books_signed_entries do |t|
      t.bigint :company_id, null: false
      t.bigint :pay_period_id, null: false
      t.string :kind, null: false, limit: 30
      # The payroll for a payday entry, the reversing tax posting for a void.
      t.bigint :source_id, null: false
      t.integer :revision, null: false
      t.date :entry_date, null: false
      t.jsonb :lines, null: false
      t.bigint :debit_cents, null: false
      t.bigint :credit_cents, null: false
      t.string :fingerprint, null: false, limit: 64
      t.string :payroll_fingerprint, null: false, limit: 64
      t.bigint :signed_by_user_id, null: false
      t.string :signed_by_name, null: false
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: "idx_books_signed_entries_tenant_key"
      t.index %i[company_id pay_period_id kind source_id revision], unique: true, name: "idx_books_signed_entries_revision"
      t.index :signed_by_user_id, name: "idx_books_signed_entries_signed_by"

      t.check_constraint "kind IN (#{quoted(KINDS)})", name: "books_signed_entries_kind_check"
      t.check_constraint "revision >= 1", name: "books_signed_entries_revision_check"
      t.check_constraint "debit_cents = credit_cents AND debit_cents > 0", name: "books_signed_entries_balance_check"
      t.check_constraint "jsonb_typeof(lines) = 'array' AND jsonb_array_length(lines) >= 2", name: "books_signed_entries_lines_check"
      t.check_constraint "fingerprint ~ '^[0-9a-f]{64}$' AND payroll_fingerprint ~ '^[0-9a-f]{64}$'", name: "books_signed_entries_fingerprint_check"
    end

    create_table :books_signed_entry_events do |t|
      t.bigint :company_id, null: false
      t.bigint :signed_entry_id, null: false
      t.string :event_type, null: false, limit: 20
      t.string :reason, limit: 500
      t.bigint :recorded_by_user_id, null: false
      t.string :recorded_by_name, null: false
      t.datetime :created_at, null: false

      # One event closes an entry: exported and withdrawn can never both happen.
      t.index :signed_entry_id, unique: true, name: "idx_books_signed_entry_events_entry"
      t.index %i[signed_entry_id company_id], name: "idx_books_signed_entry_events_tenant"
      t.index :company_id, name: "idx_books_signed_entry_events_company"
      t.index :recorded_by_user_id, name: "idx_books_signed_entry_events_recorded_by"

      t.check_constraint "event_type IN (#{quoted(EVENT_TYPES)})", name: "books_signed_entry_events_type_check"
      t.check_constraint "event_type <> 'withdrawn' OR btrim(coalesce(reason, '')) <> ''", name: "books_signed_entry_events_reason_check"
    end

    add_foreign_key :books_signed_entries, :companies, on_delete: :restrict
    add_foreign_key :books_signed_entries, :users, column: :signed_by_user_id, name: "fk_books_signed_entries_signed_by", on_delete: :restrict
    add_foreign_key :books_signed_entry_events, :companies, on_delete: :restrict
    add_foreign_key :books_signed_entry_events, :books_signed_entries, column: %i[signed_entry_id company_id], primary_key: %i[id company_id],
      name: "fk_books_signed_entry_events_entry", on_delete: :restrict
    add_foreign_key :books_signed_entry_events, :users, column: :recorded_by_user_id, name: "fk_books_signed_entry_events_recorded_by", on_delete: :restrict

    execute BooksSignedEntryGuards.schema_sql(connection.select_value("SELECT current_schema()"))
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM books_signed_entries)")
      raise ActiveRecord::IrreversibleMigration, "Signed payroll entries must be kept. Switch the module off and roll back the application code instead."
    end

    TABLES.reverse_each { |table| drop_table table }
    BooksSignedEntryGuards::FUNCTION_NAMES.each { |name| execute "DROP FUNCTION IF EXISTS #{name}()" }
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
