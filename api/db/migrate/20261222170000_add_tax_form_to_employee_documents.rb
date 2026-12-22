# frozen_string_literal: true

require_relative "support/employee_document_tax_form_guards"

# A worker's tax form in the app is a W-2GU or, for a 1099 contractor, a
# 1099-NEC Copy B. Every existing tax form row is a W-2GU. One worker can
# have both in a year (reclassified mid-year), so each form keeps its own
# revisions, and a notice kind is added for the 1099-NEC email.
#
# Run without one long transaction (the pattern of 20261218180000): each
# step takes its lock in its own short transaction under a 5s lock_timeout,
# and each is skipped when a rerun after an interruption finds it done.
# employee_documents and employee_document_notices are never locked in the
# same transaction, so this can't deadlock with a notice send, which locks
# a notice and then reads its document.
#
#   1. Add the nullable column (brief ACCESS EXCLUSIVE, no rewrite) and
#      the BEFORE INSERT trigger that fills 'w2gu' on a tax form row saved
#      without a form (EmployeeDocumentTaxFormGuards). The app before this
#      migration saves W-2GU copies that way; it keeps running during the
#      rolling deploy and again after an app rollback that keeps this
#      schema, and the trigger keeps its inserts inside the check.
#   2. Add the column's check NOT VALID, so new rows follow it from here.
#   3. Backfill 'w2gu' on existing tax form rows in the system tenant scope
#      (FORCE RLS hides every row without one). Only rows still missing a
#      form change, so a rerun does nothing.
#   4. Validate the check (SHARE UPDATE EXCLUSIVE: writers keep working).
#   5. Build the new unique index concurrently, then drop the old one
#      concurrently.
#   6. Widen the notice-kind check on employee_document_notices NOT VALID,
#      then validate it.
#
# Every step that reads or writes rows runs in the system tenant scope with
# row security on and app.rls_mode set to system for its own transaction,
# so it sees every company's rows under FORCE RLS even when db:safe_prepare
# runs with the RLS guard off. Rolling back refuses while any 1099-NEC copy
# or notice exists: the old index and kind check can't hold them. Rolling
# back drops the trigger with the column. Zero new tables, so the RLS table
# count is unchanged.
class AddTaxFormToEmployeeDocuments < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  DOCUMENTS = :employee_documents
  NOTICES = :employee_document_notices
  FORM_CHECK = "employee_documents_tax_form"
  FORM_EXPR = "(tax_year IS NULL) = (tax_form IS NULL) AND (tax_form IS NULL OR tax_form IN ('w2gu', 'form_1099_nec'))"
  KIND_CHECK = "employee_document_notices_kind"
  WIDE_KINDS = "kind IN ('w2gu_available', 'pay_stub_corrected', 'form_1099_nec_available')"
  NARROW_KINDS = "kind IN ('w2gu_available', 'pay_stub_corrected')"
  OLD_INDEX = "idx_on_employee_id_tax_year_revision_dbe51f3d5c"
  NEW_INDEX = "idx_employee_documents_tax_form_revision"
  REFUSAL = "Cannot remove the tax form column while 1099-NEC copies or 1099-NEC notices exist in the employee app."

  def up
    locked_step do
      add_column DOCUMENTS, :tax_form, :string unless column_exists?(DOCUMENTS, :tax_form)
      # CREATE OR REPLACE, so a rerun installs it again without failing.
      execute EmployeeDocumentTaxFormGuards.schema_sql
    end
    locked_step do
      add_check_constraint DOCUMENTS, FORM_EXPR, name: FORM_CHECK, validate: false unless check_exists?(DOCUMENTS, FORM_CHECK)
    end
    system_step("Mark existing employee tax form copies as W-2GU") do
      filled = exec_update(<<~SQL.squish)
        UPDATE employee_documents SET tax_form = 'w2gu' WHERE tax_year IS NOT NULL AND tax_form IS NULL
      SQL
      say "Marked #{filled} existing employee tax form cop#{filled == 1 ? 'y' : 'ies'} as W-2GU", true
    end
    locked_step { validate_check_constraint DOCUMENTS, name: FORM_CHECK unless validated?(DOCUMENTS, FORM_CHECK) }
    drop_invalid_index(NEW_INDEX)
    add_index DOCUMENTS, %i[employee_id tax_year tax_form revision], unique: true, where: "tax_year IS NOT NULL",
      name: NEW_INDEX, algorithm: :concurrently, if_not_exists: true
    remove_index DOCUMENTS, name: OLD_INDEX, algorithm: :concurrently, if_exists: true

    locked_step do
      unless check_definition(NOTICES, KIND_CHECK)&.include?("form_1099_nec_available")
        remove_check_constraint NOTICES, name: KIND_CHECK if check_exists?(NOTICES, KIND_CHECK)
        add_check_constraint NOTICES, WIDE_KINDS, name: KIND_CHECK, validate: false
      end
    end
    locked_step { validate_check_constraint NOTICES, name: KIND_CHECK unless validated?(NOTICES, KIND_CHECK) }
  end

  # Every check for 1099-NEC rows reads in the system scope with row
  # security on (system_step), so under FORCE RLS it sees every company's
  # rows instead of failing or quietly seeing none.
  def down
    refuse_while_1099_rows_exist!
    system_step("Narrow the employee document notice kinds") do
      # Blocks new notices until the narrowing commits.
      execute "LOCK TABLE #{NOTICES} IN SHARE ROW EXCLUSIVE MODE"
      raise ActiveRecord::IrreversibleMigration, REFUSAL if any_1099_notices?

      unless check_definition(NOTICES, KIND_CHECK)&.exclude?("form_1099_nec_available")
        remove_check_constraint NOTICES, name: KIND_CHECK if check_exists?(NOTICES, KIND_CHECK)
        add_check_constraint NOTICES, NARROW_KINDS, name: KIND_CHECK, validate: false
      end
    end
    locked_step { validate_check_constraint NOTICES, name: KIND_CHECK unless validated?(NOTICES, KIND_CHECK) }
    drop_invalid_index(OLD_INDEX)
    add_index DOCUMENTS, %i[employee_id tax_year revision], unique: true, where: "tax_year IS NOT NULL",
      name: OLD_INDEX, algorithm: :concurrently, if_not_exists: true
    system_step("Remove the employee document tax form column") do
      # Blocks new copies until the column is gone.
      execute "LOCK TABLE #{DOCUMENTS} IN SHARE ROW EXCLUSIVE MODE"
      raise ActiveRecord::IrreversibleMigration, REFUSAL if any_1099_documents?

      remove_index DOCUMENTS, name: NEW_INDEX, if_exists: true
      remove_check_constraint DOCUMENTS, name: FORM_CHECK if check_exists?(DOCUMENTS, FORM_CHECK)
      execute EmployeeDocumentTaxFormGuards.drop_sql
      remove_column DOCUMENTS, :tax_form if column_exists?(DOCUMENTS, :tax_form)
    end
  end

  private

  # DDL steps read no rows, so row security is off for them. A step that
  # reads or writes rows runs as system_step instead.
  def locked_step(row_security: false)
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      # Set either way, so a step never inherits the setting of the one before.
      execute "SET LOCAL row_security = #{row_security ? 'on' : 'off'}"
      # db:safe_prepare runs migrations with the RLS guard off, where
      # TenantScope.as_system sets nothing; the policies still need system
      # mode for this transaction to see every company's rows.
      execute "SELECT set_config('app.rls_mode', 'system', true)" if row_security
      yield
    end
  end

  # A step that reads or writes rows: in the system tenant scope, with row
  # security on and system mode set in its own transaction.
  def system_step(reason, &)
    TenantScope.as_system(reason: reason) { locked_step(row_security: true, &) }
  end

  def refuse_while_1099_rows_exist!
    found = system_step("Check for 1099-NEC copies before removing the tax form column") do
      any_1099_documents? || any_1099_notices?
    end
    raise ActiveRecord::IrreversibleMigration, REFUSAL if found
  end

  def any_1099_documents?
    column_exists?(DOCUMENTS, :tax_form) &&
      connection.select_value("SELECT EXISTS (SELECT 1 FROM #{DOCUMENTS} WHERE tax_form = 'form_1099_nec')")
  end

  def any_1099_notices?
    connection.select_value("SELECT EXISTS (SELECT 1 FROM #{NOTICES} WHERE kind = 'form_1099_nec_available')")
  end

  # A concurrent build that was interrupted leaves an invalid index behind;
  # drop it so the rerun builds it again.
  def drop_invalid_index(name)
    invalid = connection.select_value(<<~SQL.squish)
      SELECT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        WHERE c.relname = #{connection.quote(name)} AND NOT i.indisvalid)
    SQL
    execute "DROP INDEX CONCURRENTLY IF EXISTS #{connection.quote_table_name(name)}" if invalid
  end

  def check_exists?(table, name)
    !check_definition(table, name).nil?
  end

  def check_definition(table, name)
    connection.select_value(<<~SQL.squish)
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conrelid = '#{table}'::regclass AND conname = #{connection.quote(name)}
    SQL
  end

  def validated?(table, name)
    connection.select_value(<<~SQL.squish) == true
      SELECT convalidated FROM pg_constraint WHERE conrelid = '#{table}'::regclass AND conname = #{connection.quote(name)}
    SQL
  end
end
