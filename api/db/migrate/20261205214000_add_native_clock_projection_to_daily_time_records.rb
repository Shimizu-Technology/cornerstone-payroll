# frozen_string_literal: true

class AddNativeClockProjectionToDailyTimeRecords < ActiveRecord::Migration[8.1]
  REVISION_LINEAGE_INDEX = :idx_daily_time_records_revision_lineage
  NATIVE_CLOCK_CONTRACT_CHECK = :daily_time_records_native_clock_contract_check

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :daily_time_records, :projection_fingerprint, :string, limit: 64
    add_column :daily_time_records, :projection_evidence, :jsonb, null: false, default: {}

    remove_check_constraint :daily_time_records, name: "daily_time_records_ledger_check"
    add_check_constraint :daily_time_records,
      "ledger_key IN ('authoritative', 'parallel', 'test', 'historical', 'native_clock')",
      name: "daily_time_records_ledger_check"

    remove_check_constraint :daily_time_records, name: "daily_time_records_source_check"
    add_check_constraint :daily_time_records,
      "source IN ('schedule', 'import', 'manual', 'correction_reference', 'production_backfill', 'native_clock')",
      name: "daily_time_records_source_check"

    add_check_constraint :daily_time_records,
      "(ledger_key = 'native_clock' AND source = 'native_clock' AND actual_worked_hours IS NOT NULL " \
      "AND projection_fingerprint IS NOT NULL AND projection_fingerprint ~ '^[0-9a-f]{64}$') " \
      "OR (ledger_key <> 'native_clock' AND source <> 'native_clock' " \
      "AND projection_fingerprint IS NULL AND projection_evidence = '{}'::jsonb)",
      name: NATIVE_CLOCK_CONTRACT_CHECK

    add_index :daily_time_records,
      %i[employee_id work_date ledger_key revision],
      unique: true,
      where: "ledger_key = 'native_clock'",
      name: REVISION_LINEAGE_INDEX
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE daily_time_records IN ACCESS EXCLUSIVE MODE"

    has_native_clock_rows = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1
        FROM daily_time_records
        WHERE ledger_key = 'native_clock' OR source = 'native_clock'
      )
    SQL

    if has_native_clock_rows
      raise ActiveRecord::IrreversibleMigration,
        "Retained native_clock DailyTimeRecord projections exist; rolling back would violate legacy constraints."
    end

    remove_index :daily_time_records, name: REVISION_LINEAGE_INDEX
    remove_check_constraint :daily_time_records, name: NATIVE_CLOCK_CONTRACT_CHECK

    remove_check_constraint :daily_time_records, name: "daily_time_records_source_check"
    add_check_constraint :daily_time_records,
      "source IN ('schedule', 'import', 'manual', 'correction_reference', 'production_backfill')",
      name: "daily_time_records_source_check"

    remove_check_constraint :daily_time_records, name: "daily_time_records_ledger_check"
    add_check_constraint :daily_time_records,
      "ledger_key IN ('authoritative', 'parallel', 'test', 'historical')",
      name: "daily_time_records_ledger_check"

    remove_column :daily_time_records, :projection_evidence
    remove_column :daily_time_records, :projection_fingerprint
  end
end
