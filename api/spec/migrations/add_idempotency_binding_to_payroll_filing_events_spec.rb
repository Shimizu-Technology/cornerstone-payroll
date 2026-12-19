# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205160000_add_idempotency_binding_to_payroll_filing_events")
require Rails.root.join("db/migrate/20261205160050_add_payroll_filing_event_correction_record_index")
require Rails.root.join("db/migrate/20261205160100_validate_payroll_filing_event_idempotency_binding")

RSpec.describe "PayrollFilingEvent idempotency binding migrations", :ddl do
  self.use_transactional_tests = false

  let(:add_migration) { AddIdempotencyBindingToPayrollFilingEvents.new }
  let(:index_migration) { AddPayrollFilingEventCorrectionRecordIndex.new }
  let(:validate_migration) { ValidatePayrollFilingEventIdempotencyBinding.new }

  def run_transactional(migration, direction)
    ApplicationRecord.transaction do
      migration.suppress_messages { migration.public_send(direction) }
    end
  end

  CONCURRENT_INDEX_NAMES = %w[
    idx_payroll_filing_events_correction_record
    idx_payroll_filings_unique_amendment_parent
    idx_payroll_filings_unique_external_root_annual
    idx_payroll_filings_unique_external_root_quarterly
  ].freeze

  # An interrupted concurrent build leaves an invalid index behind under the
  # same name; the index migration drops and rebuilds those.
  def valid_index?(name)
    ApplicationRecord.connection.select_value(
      ApplicationRecord.sanitize_sql_array([
        "SELECT i.indisvalid FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = ?",
        name
      ])
    ) == true
  end

  def ensure_migrations_up!
    connection = ApplicationRecord.connection
    unless connection.column_exists?(:payroll_filing_events, :request_filing_kind)
      run_transactional(add_migration, :up)
    end
    unless CONCURRENT_INDEX_NAMES.all? { |name| valid_index?(name) }
      index_migration.suppress_messages { index_migration.up }
    end
    run_transactional(validate_migration, :up)
    PayrollFilingEvent.reset_column_information
  end

  it "rolls back cleanly and restores columns, partial index, check constraints, and lineage trigger" do
    run_transactional(validate_migration, :down)
    index_migration.suppress_messages { index_migration.down }
    run_transactional(add_migration, :down)
    PayrollFilingEvent.reset_column_information

    expect(PayrollFilingEvent.column_names).not_to include(
      "request_filing_kind",
      "request_amendment_track",
      "request_expected_head_id",
      "request_expected_effective_baseline_id",
      "request_sequence_number",
      "correction_record_type",
      "correction_record_id",
      "request_external_original_reference",
      "request_external_original_document_id",
      "request_occurred_at_omitted",
      "request_correction_group_id",
      "request_evidence_digest"
    )
    expect(ApplicationRecord.connection.index_exists?(:payroll_filing_events, name: "idx_payroll_filing_events_correction_record")).to be(false)
    expect(ApplicationRecord.connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_unique_amendment_parent")).to be(false)
    expect(ApplicationRecord.connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_unique_external_root_annual")).to be(false)
    expect(ApplicationRecord.connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_unique_external_root_quarterly")).to be(false)

    run_transactional(add_migration, :up)
    index_migration.suppress_messages { index_migration.up }
    run_transactional(validate_migration, :up)
    PayrollFilingEvent.reset_column_information

    expect(PayrollFilingEvent.column_names).to include(
      "request_filing_kind",
      "request_amendment_track",
      "request_expected_head_id",
      "request_expected_effective_baseline_id",
      "request_sequence_number",
      "correction_record_type",
      "correction_record_id",
      "request_external_original_reference",
      "request_external_original_document_id",
      "request_occurred_at_omitted",
      "request_correction_group_id",
      "request_evidence_digest"
    )
    expect(ApplicationRecord.connection.index_exists?(:payroll_filing_events, name: "idx_payroll_filing_events_correction_record")).to be(true)
    %w[
      idx_payroll_filings_unique_amendment_parent
      idx_payroll_filings_unique_external_root_annual
      idx_payroll_filings_unique_external_root_quarterly
    ].each do |index_name|
      expect(ApplicationRecord.connection.index_exists?(:payroll_filing_records, name: index_name)).to be(true)
      valid = ApplicationRecord.connection.select_value(<<~SQL)
        SELECT i.indisvalid
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema()
          AND c.relname = #{ApplicationRecord.connection.quote(index_name)}
      SQL
      expect(valid).to be(true), "Expected #{index_name} to be valid in pg_index"
    end
    expect(DatabaseIntegrity.verify!).to be(true)
  ensure
    ensure_migrations_up!
    DdlStatementCache.reset!
  end
end
