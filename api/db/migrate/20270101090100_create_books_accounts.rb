# frozen_string_literal: true

require_relative "support/books_account_guards"

# Books step 1, part B1: a client's accounts as its own books name them, and
# which account each part of a payroll entry uses.
#
# books_account_choices holds both category matches ("category:net_pay") and
# answers to the payroll entry's open questions ("loan:12"). Rows are only
# added: a new row names the one it replaces, so two people changing the same
# choice at once can't both win, and the old choice stays as history.
#
# Two new tables under the standard company RLS policy. Nothing in payroll
# reads or writes them, and only the demo-only payroll.accounting_entries
# switch opens the endpoints that do.
class CreateBooksAccounts < ActiveRecord::Migration[8.1]
  TABLES = %i[books_accounts books_account_choices].freeze
  ACCOUNT_TYPES = %w[asset liability equity income expense].freeze
  TREATMENTS = %w[use_account company_advance owed_to_lender reimbursement_claim new_expense employer_contribution].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :books_accounts do |t|
      t.bigint :company_id, null: false
      # The full path for a subaccount, as the client's books write it.
      t.string :name, null: false, limit: 500
      t.string :number, limit: 50
      t.string :account_type, null: false, limit: 20
      t.datetime :retired_at
      t.bigint :retired_by_user_id
      t.bigint :created_by_user_id, null: false
      t.integer :lock_version, null: false, default: 0
      t.timestamps null: false

      t.index %i[id company_id], unique: true, name: "idx_books_accounts_tenant_key"
      t.index "company_id, lower(name)", unique: true, where: "retired_at IS NULL", name: "idx_books_accounts_active_name"
      t.index "company_id, lower(number)", unique: true, where: "retired_at IS NULL AND number IS NOT NULL", name: "idx_books_accounts_active_number"
      t.index :company_id, name: "idx_books_accounts_company"
      t.index :created_by_user_id, name: "idx_books_accounts_created_by"
      t.index :retired_by_user_id, where: "retired_by_user_id IS NOT NULL", name: "idx_books_accounts_retired_by"

      t.check_constraint "account_type IN (#{quoted(ACCOUNT_TYPES)})", name: "books_accounts_type_check"
      t.check_constraint "name = btrim(name) AND name <> '' AND name !~ '[[:cntrl:]]'", name: "books_accounts_name_check"
      t.check_constraint "number IS NULL OR (number = btrim(number) AND number <> '' AND number !~ '[[:cntrl:]]')", name: "books_accounts_number_check"
      t.check_constraint "(retired_at IS NULL) = (retired_by_user_id IS NULL)", name: "books_accounts_retired_check"
    end

    create_table :books_account_choices do |t|
      t.bigint :company_id, null: false
      t.string :choice_key, null: false, limit: 1000
      t.string :treatment, null: false, limit: 30
      t.bigint :account_id, null: false
      # Only an employer contribution needs two: its expense, and account_id for what is owed.
      t.bigint :expense_account_id
      t.bigint :replaces_choice_id
      t.bigint :chosen_by_user_id, null: false
      t.datetime :created_at, null: false

      t.index %i[id company_id choice_key], unique: true, name: "idx_books_account_choices_chain_key"
      t.index %i[company_id choice_key], unique: true, where: "replaces_choice_id IS NULL", name: "idx_books_account_choices_first"
      t.index :replaces_choice_id, unique: true, where: "replaces_choice_id IS NOT NULL", name: "idx_books_account_choices_replaces"
      t.index %i[company_id choice_key id], name: "idx_books_account_choices_history"
      t.index %i[account_id company_id], name: "idx_books_account_choices_account"
      t.index %i[expense_account_id company_id], where: "expense_account_id IS NOT NULL", name: "idx_books_account_choices_expense_account"
      t.index :chosen_by_user_id, name: "idx_books_account_choices_chosen_by"

      t.check_constraint "treatment IN (#{quoted(TREATMENTS)})", name: "books_account_choices_treatment_check"
      t.check_constraint "choice_key <> ''", name: "books_account_choices_key_check"
      t.check_constraint "(treatment = 'employer_contribution') = (expense_account_id IS NOT NULL)", name: "books_account_choices_expense_check"
    end

    add_foreign_key :books_accounts, :companies, on_delete: :restrict
    add_foreign_key :books_accounts, :users, column: :created_by_user_id, name: "fk_books_accounts_created_by", on_delete: :restrict
    add_foreign_key :books_accounts, :users, column: :retired_by_user_id, name: "fk_books_accounts_retired_by", on_delete: :restrict
    add_foreign_key :books_account_choices, :companies, on_delete: :restrict
    add_foreign_key :books_account_choices, :books_accounts, column: %i[account_id company_id], primary_key: %i[id company_id],
      name: "fk_books_account_choices_account", on_delete: :restrict
    add_foreign_key :books_account_choices, :books_accounts, column: %i[expense_account_id company_id], primary_key: %i[id company_id],
      name: "fk_books_account_choices_expense_account", on_delete: :restrict
    # The replaced choice is an earlier one for the same company and question.
    add_foreign_key :books_account_choices, :books_account_choices, column: %i[replaces_choice_id company_id choice_key],
      primary_key: %i[id company_id choice_key], name: "fk_books_account_choices_replaces", on_delete: :restrict
    add_foreign_key :books_account_choices, :users, column: :chosen_by_user_id, name: "fk_books_account_choices_chosen_by", on_delete: :restrict

    execute BooksAccountGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM books_accounts)")
      raise ActiveRecord::IrreversibleMigration, "Books accounts exist and must be kept. Switch the module off and roll back the application code instead."
    end

    TABLES.reverse_each { |table| drop_table table }
    BooksAccountGuards::FUNCTION_NAMES.each { |name| execute "DROP FUNCTION IF EXISTS #{name}()" }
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
