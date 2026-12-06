# frozen_string_literal: true

# Upload malware scanning prerequisites (design 2026-12-06 §1, gap 3). Six
# staff upload paths store files with no scan status. Each gets one, defaulting
# to not_scanned: a constant default is a catalog-only change, so no existing
# row is rewritten, and the no-op scanner keeps every new upload not_scanned.
class AddScanStatusToStaffUploads < ActiveRecord::Migration[8.1]
  STATUSES = "('not_scanned', 'pending', 'clean', 'infected', 'error')"
  COLUMNS = {
    expense_artifacts: :scan_status,
    invoice_chat_messages: :scan_status,
    payroll_intake_documents: :scan_status,
    historical_import_source_files: :scan_status,
    timecards: :scan_status,
    companies: :brand_logo_scan_status,
    invoice_billing_profiles: :logo_scan_status
  }.freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    COLUMNS.each do |table, column|
      add_column table, column, :string, null: false, default: "not_scanned"
      add_check_constraint table, "#{column} IN #{STATUSES}", name: "#{table}_#{column}_check"
    end
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{COLUMNS.keys.join(', ')} IN ACCESS EXCLUSIVE MODE"
    # Dropping the columns would erase recorded scanner results.
    COLUMNS.each do |table, column|
      if select_value("SELECT EXISTS (SELECT 1 FROM #{table} WHERE #{column} <> 'not_scanned')")
        raise ActiveRecord::IrreversibleMigration, "#{table}.#{column} holds scanner results; roll forward instead."
      end
    end
    COLUMNS.each do |table, column|
      remove_check_constraint table, name: "#{table}_#{column}_check"
      remove_column table, column
    end
  end
end
