# frozen_string_literal: true

class IndexPayrollBridgeOverlapSources < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEXES = {
    payroll_items: [ :idx_payroll_items_overlap_identity, %i[id company_id employee_id] ],
    historical_paychecks: [ :idx_historical_paychecks_overlap_identity, %i[id company_id employee_id historical_import_batch_id] ],
    historical_ytd_bridges: [ :idx_historical_ytd_bridges_overlap_revision, %i[id company_id historical_import_batch_id revision] ]
  }.freeze

  def up
    INDEXES.each do |table, (name, columns)|
      invalid = connection.select_value("SELECT NOT indisvalid FROM pg_index WHERE indexrelid = to_regclass(#{connection.quote(name.to_s)})")
      remove_index table, name: name, algorithm: :concurrently if invalid
      add_index table, columns, name: name, unique: true, algorithm: :concurrently, if_not_exists: true
    end
  end

  def down
    INDEXES.each { |table, (name, _)| remove_index table, name: name, algorithm: :concurrently, if_exists: true }
  end
end
