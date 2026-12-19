# frozen_string_literal: true

# Upload malware scanning prerequisites: ClientDocumentScanRecoveryJob looks
# for stale pending scans on each staff upload table every five minutes. These
# partial indexes cover only pending rows, so the sweep never scans the whole
# table, and they are built concurrently so no write waits on them.
class IndexPendingStaffUploadScans < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  LOCK_TIMEOUT = "5s"
  # The scan status columns added by 20261206220100.
  COLUMNS = {
    companies: :brand_logo_scan_status,
    invoice_billing_profiles: :logo_scan_status,
    expense_artifacts: :scan_status,
    invoice_chat_messages: :scan_status,
    payroll_intake_documents: :scan_status,
    historical_import_source_files: :scan_status,
    timecards: :scan_status
  }.freeze

  def self.index_name(table) = "idx_#{table}_pending_scans"

  def up
    with_session_lock_timeout do
      COLUMNS.each do |table, column|
        name = self.class.index_name(table)
        remove_index table, name: name, algorithm: :concurrently, if_exists: true if invalid_index?(name)
        add_index table, [ column, :updated_at ], where: "#{column} = 'pending'", name: name,
          algorithm: :concurrently, if_not_exists: true
      end
    end
  end

  def down
    with_session_lock_timeout do
      COLUMNS.each_key do |table|
        remove_index table, name: self.class.index_name(table), algorithm: :concurrently, if_exists: true
      end
    end
  end

  private

  # CONCURRENTLY runs outside a transaction, so SET LOCAL would have no effect.
  def with_session_lock_timeout
    previous = select_value("SHOW lock_timeout")
    execute "SET lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
    yield
  ensure
    execute "SET lock_timeout = #{connection.quote(previous || '0')}"
  end

  def invalid_index?(name)
    select_value(<<~SQL).present?
      SELECT 1
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema()
        AND c.relname = #{connection.quote(name)}
        AND NOT i.indisvalid
    SQL
  end
end
