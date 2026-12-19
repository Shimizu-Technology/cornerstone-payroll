# frozen_string_literal: true

# Upload malware scanning prerequisites (design 2026-12-06 §1, gap 3). Six
# staff upload paths store files with no scan status. Each gets one, defaulting
# to not_scanned: a constant default is a catalog-only change, so no existing
# row is rewritten, and the no-op scanner keeps every new upload not_scanned.
#
# Each table takes its ACCESS EXCLUSIVE lock in its own short transaction,
# companies first to match the app's lock order, and the checks are added NOT
# VALID then validated per table under a weaker lock. The recovery sweep's
# partial indexes are built concurrently in 20261206220200.
class AddScanStatusToStaffUploads < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  STATUSES = "('not_scanned', 'pending', 'clean', 'infected', 'error')"
  COLUMNS = {
    companies: :brand_logo_scan_status,
    invoice_billing_profiles: :logo_scan_status,
    expense_artifacts: :scan_status,
    invoice_chat_messages: :scan_status,
    payroll_intake_documents: :scan_status,
    historical_import_source_files: :scan_status,
    timecards: :scan_status
  }.freeze

  def self.check_name(table, column) = "#{table}_#{column}_check"

  def up
    COLUMNS.each do |table, column|
      with_short_ddl_transaction do
        add_column table, column, :string, null: false, default: "not_scanned", if_not_exists: true
        # if_not_exists would also compare validate: false, so a rerun after
        # validation must look the check up by name.
        unless check_constraint_exists?(table, name: self.class.check_name(table, column))
          add_check_constraint table, "#{column} IN #{STATUSES}", name: self.class.check_name(table, column), validate: false
        end
      end
    end
    COLUMNS.each do |table, column|
      with_short_ddl_transaction { validate_check_constraint table, name: self.class.check_name(table, column) }
    end
  end

  def down
    # Dropping the columns would erase recorded scanner results. Check every
    # table first so a refusal leaves the schema whole, then recheck each one
    # under its lock before dropping.
    with_short_ddl_transaction { COLUMNS.each { |table, column| refuse_scanner_results!(table, column) } }
    COLUMNS.reverse_each do |table, column|
      with_short_ddl_transaction do
        execute "LOCK TABLE #{table} IN ACCESS EXCLUSIVE MODE"
        refuse_scanner_results!(table, column)
        remove_check_constraint table, name: self.class.check_name(table, column), if_exists: true
        remove_column table, column, if_exists: true
      end
    end
  end

  private

  def with_short_ddl_transaction
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      # Forced RLS would hide rows from the checks in #down.
      execute "SET LOCAL row_security = off"
      yield
    end
  end

  def refuse_scanner_results!(table, column)
    return unless column_exists?(table, column)
    return unless select_value("SELECT EXISTS (SELECT 1 FROM #{table} WHERE #{column} <> 'not_scanned')")

    raise ActiveRecord::IrreversibleMigration, "#{table}.#{column} holds scanner results; roll forward instead."
  end
end
