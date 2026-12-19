# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205130000_add_lineage_to_payroll_filing_records")
require Rails.root.join("db/migrate/20261205130050_add_payroll_filing_record_lineage_indexes")
require Rails.root.join("db/migrate/20261205130100_validate_and_swap_payroll_filing_record_lineage")
require Rails.root.join("db/migrate/20261205160050_add_payroll_filing_event_correction_record_index")
require Rails.root.join("db/migrate/20261205160100_validate_payroll_filing_event_idempotency_binding")
require Rails.root.join("db/migrate/20261205170100_protect_agency_notice_retained_documents")
require Rails.root.join("db/migrate/20261206020100_protect_form_941x_retained_documents")
require Rails.root.join("db/migrate/20261206030100_protect_w2c_retained_documents")
require Rails.root.join("db/migrate/20261207060100_protect_fulfillment_step_proof_documents")

RSpec.describe "PayrollFilingRecord lineage migrations", :ddl do
  self.use_transactional_tests = false

  let(:add_migration) { AddLineageToPayrollFilingRecords.new }
  let(:index_migration) { AddPayrollFilingRecordLineageIndexes.new }
  let(:validate_migration) { ValidateAndSwapPayrollFilingRecordLineage.new }
  let(:amendment_index_migration) { AddPayrollFilingEventCorrectionRecordIndex.new }
  let(:validate_idempotency_migration) { ValidatePayrollFilingEventIdempotencyBinding.new }
  let(:agency_notice_retention_migration) { ProtectAgencyNoticeRetainedDocuments.new }
  let(:form_941x_retention_migration) { ProtectForm941xRetainedDocuments.new }
  let(:w2c_retention_migration) { ProtectW2cRetainedDocuments.new }
  let(:fulfillment_retention_migration) { ProtectFulfillmentStepProofDocuments.new }

  def run_transactional(migration, direction)
    ApplicationRecord.transaction do
      migration.suppress_messages { migration.public_send(direction) }
    end
  end

  def create_legacy_original(company, **extra)
    PayrollFilingRecord.create!(
      company: company,
      filing_type: "w1",
      tax_year: 2026,
      quarter: 3,
      status: "submitted",
      submitted_at: Time.current,
      confirmation_number: "W1-LEGACY",
      source_fingerprint: "a" * 64,
      **extra
    )
  end

  def ensure_lineage_migrations_up!
    connection = ApplicationRecord.connection
    unless connection.column_exists?(:payroll_filing_records, :filing_kind)
      run_transactional(add_migration, :up)
    end
    unless connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_active_original_quarterly")
      index_migration.suppress_messages { index_migration.up }
    end
    if connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_annual_identity")
      run_transactional(validate_migration, :up)
    end
    unless connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_unique_amendment_parent") &&
        connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_unique_external_root_annual") &&
        connection.index_exists?(:payroll_filing_records, name: "idx_payroll_filings_unique_external_root_quarterly")
      amendment_index_migration.suppress_messages { amendment_index_migration.up }
    end
    run_transactional(validate_idempotency_migration, :up)
    if connection.table_exists?(:agency_notices)
      run_transactional(agency_notice_retention_migration, :up)
    end
    if connection.table_exists?(:form_941x_corrections)
      run_transactional(form_941x_retention_migration, :up)
    end
    if connection.table_exists?(:w2c_correction_batches)
      run_transactional(w2c_retention_migration, :up)
    end
    if connection.table_exists?(:pay_period_fulfillment_steps)
      run_transactional(fulfillment_retention_migration, :up)
    end
  end

  def cleanup_tenant!(company, organization)
    if company&.persisted?
      ApplicationRecord.transaction do
        PayrollFilingRecord.where(company_id: company.id).where.not(supersedes_filing_record_id: nil).delete_all
        PayrollFilingRecord.where(company_id: company.id).delete_all
      end
      company.destroy!
    end
    if organization&.persisted? && !Company.where(organization_id: organization.id).exists?
      FinanceBook.where(organization_id: organization.id).delete_all
      organization.delete
    end
  end

  it "rolls back cleanly and restores lineage schema, concurrent indexes, and triggers when only legacy single-row originals exist" do
    organization = create(:organization, slug: "lineage-mig-#{SecureRandom.hex(6)}")
    company = create(:company, organization: organization)
    legacy = create_legacy_original(company)

    run_transactional(validate_migration, :down)
    amendment_index_migration.suppress_messages { amendment_index_migration.down }
    index_migration.suppress_messages { index_migration.down }
    run_transactional(add_migration, :down)
    PayrollFilingRecord.reset_column_information
    PayrollFilingEvent.reset_column_information

    expect(PayrollFilingRecord.column_names).not_to include("filing_kind", "sequence_number", "lineage_preserved", "superseded_at")
    expect(PayrollFilingEvent.column_names).not_to include("request_target_record_id", "request_target_omitted")
    index_names = ApplicationRecord.connection.indexes(:payroll_filing_records).map(&:name)
    expect(index_names).to include("idx_payroll_filings_annual_identity", "idx_payroll_filings_quarterly_identity")
    expect(index_names).not_to include(
      "idx_payroll_filings_active_original_quarterly",
      "idx_payroll_filings_unique_amendment_parent",
      "idx_payroll_filings_unique_external_root_annual",
      "idx_payroll_filings_unique_external_root_quarterly"
    )

    run_transactional(add_migration, :up)
    index_migration.suppress_messages { index_migration.up }
    run_transactional(validate_migration, :up)
    amendment_index_migration.suppress_messages { amendment_index_migration.up }
    run_transactional(validate_idempotency_migration, :up)
    run_transactional(agency_notice_retention_migration, :up)
    run_transactional(form_941x_retention_migration, :up) if ApplicationRecord.connection.table_exists?(:form_941x_corrections)
    run_transactional(w2c_retention_migration, :up) if ApplicationRecord.connection.table_exists?(:w2c_correction_batches)
    run_transactional(fulfillment_retention_migration, :up) if ApplicationRecord.connection.table_exists?(:pay_period_fulfillment_steps)
    PayrollFilingRecord.reset_column_information
    PayrollFilingEvent.reset_column_information

    expect(PayrollFilingRecord.column_names).to include(
      "filing_kind", "sequence_number", "amendment_track", "lineage_preserved",
      "superseded_at", "correction_group_id", "supersedes_filing_record_id",
      "effective_baseline_filing_record_id", "external_original_reference", "external_original_document_id"
    )
    expect(PayrollFilingEvent.column_names).to include("request_target_record_id", "request_target_omitted")
    restored_indexes = ApplicationRecord.connection.indexes(:payroll_filing_records).map(&:name)
    expect(restored_indexes).not_to include("idx_payroll_filings_annual_identity", "idx_payroll_filings_quarterly_identity")
    %w[
      idx_payroll_filings_active_original_annual
      idx_payroll_filings_active_original_quarterly
      idx_payroll_filings_sequence_annual
      idx_payroll_filings_sequence_quarterly
      idx_payroll_filings_non_forking_parent
      idx_payroll_filings_unique_amendment_parent
      idx_payroll_filings_unique_external_root_annual
      idx_payroll_filings_unique_external_root_quarterly
      idx_payroll_filings_inflight_amendment_annual
      idx_payroll_filings_inflight_amendment_quarterly
    ].each do |index_name|
      expect(restored_indexes).to include(index_name)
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
    expect(PayrollFilingRecord.find(legacy.id)).to have_attributes(
      filing_kind: "original",
      sequence_number: 1,
      amendment_track: "",
      lineage_preserved: false,
      confirmation_number: "W1-LEGACY"
    )
    expect(DatabaseIntegrity.verify!).to be(true)
  ensure
    ensure_lineage_migrations_up!
    cleanup_tenant!(company, organization)
    DdlStatementCache.reset!
  end

  it "refuses rollback once lineage_preserved or multi-attempt rows exist and guides operators to a lineage-aware build" do
    organization = create(:organization, slug: "lineage-mig-#{SecureRandom.hex(6)}")
    company = create(:company, organization: organization)
    preserved = nil
    replacement = nil

    ApplicationRecord.transaction do
      preserved = create_legacy_original(company, lineage_preserved: true, status: "rejected", resolved_at: 1.hour.ago)
      preserved.update!(superseded_at: 30.minutes.ago)
      replacement = create_legacy_original(
        company,
        sequence_number: 2,
        lineage_preserved: true,
        supersedes_filing_record: preserved,
        confirmation_number: "W1-ATTEMPT-2"
      )
    end

    expect do
      run_transactional(validate_migration, :down)
    end.to raise_error(
      ActiveRecord::IrreversibleMigration,
      /Roll back only to a lineage-aware build, or fix forward/
    )

    expect do
      index_migration.suppress_messages { index_migration.down }
    end.to raise_error(
      ActiveRecord::IrreversibleMigration,
      /Roll back only to a lineage-aware build, or fix forward/
    )

    expect do
      run_transactional(add_migration, :down)
    end.to raise_error(
      ActiveRecord::IrreversibleMigration,
      /Roll back only to a lineage-aware build, or fix forward/
    )

    expect(preserved.reload.superseded_at).to be_present
    expect(replacement.reload.sequence_number).to eq(2)
  ensure
    cleanup_tenant!(company, organization)
    DdlStatementCache.reset!
  end
end
