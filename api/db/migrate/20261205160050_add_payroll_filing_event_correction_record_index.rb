# frozen_string_literal: true

# M4.5 p1.03 concurrent index migration: adds a partial lookup index for
# correction-record bindings on payroll_filing_events without blocking writes.
class AddPayrollFilingEventCorrectionRecordIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "idx_payroll_filing_events_correction_record"

  def up
    if invalid_index?(INDEX_NAME)
      remove_index :payroll_filing_events, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
    end

    add_index :payroll_filing_events,
      %i[company_id correction_record_type correction_record_id],
      where: "correction_record_id IS NOT NULL",
      name: INDEX_NAME,
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :payroll_filing_events, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
  end

  private

  def invalid_index?(index_name)
    select_value(<<~SQL).present?
      SELECT 1
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema()
        AND c.relname = #{connection.quote(index_name)}
        AND NOT i.indisvalid
    SQL
  end
end
