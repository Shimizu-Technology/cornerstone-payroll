# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205130000_add_lineage_to_payroll_filing_records")
require Rails.root.join("db/migrate/20261205130100_validate_and_swap_payroll_filing_record_lineage")

RSpec.describe "PayrollFilingRecord lineage migrations", :ddl do
  let(:add_migration) { AddLineageToPayrollFilingRecords.new }
  let(:validate_migration) { ValidateAndSwapPayrollFilingRecordLineage.new }
  let(:company) { create(:company) }

  after do
    ActiveRecord::Base.connection_pool.connections.each(&:clear_cache!)
    ActiveRecord::Base.connection.clear_cache!
    PayrollFilingRecord.reset_column_information
  end

  def create_legacy_original(**extra)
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

  it "rolls back cleanly and restores lineage schema, indexes, and triggers when only legacy single-row originals exist" do
    legacy = create_legacy_original

    ApplicationRecord.transaction(requires_new: true) do
      validate_migration.suppress_messages { validate_migration.down }
      add_migration.suppress_messages { add_migration.down }
      PayrollFilingRecord.reset_column_information

      expect(PayrollFilingRecord.column_names).not_to include("filing_kind", "sequence_number", "lineage_preserved", "superseded_at")
      index_names = ApplicationRecord.connection.indexes(:payroll_filing_records).map(&:name)
      expect(index_names).to include("idx_payroll_filings_annual_identity", "idx_payroll_filings_quarterly_identity")
      expect(index_names).not_to include("idx_payroll_filings_active_original_quarterly")

      add_migration.suppress_messages { add_migration.up }
      validate_migration.suppress_messages { validate_migration.up }
      PayrollFilingRecord.reset_column_information

      expect(PayrollFilingRecord.column_names).to include(
        "filing_kind", "sequence_number", "amendment_track", "lineage_preserved",
        "superseded_at", "correction_group_id", "supersedes_filing_record_id",
        "effective_baseline_filing_record_id", "external_original_reference", "external_original_document_id"
      )
      restored_indexes = ApplicationRecord.connection.indexes(:payroll_filing_records).map(&:name)
      expect(restored_indexes).not_to include("idx_payroll_filings_annual_identity", "idx_payroll_filings_quarterly_identity")
      expect(restored_indexes).to include(
        "idx_payroll_filings_active_original_annual",
        "idx_payroll_filings_active_original_quarterly",
        "idx_payroll_filings_sequence_annual",
        "idx_payroll_filings_sequence_quarterly",
        "idx_payroll_filings_non_forking_parent",
        "idx_payroll_filings_inflight_amendment_annual",
        "idx_payroll_filings_inflight_amendment_quarterly"
      )
      expect(PayrollFilingRecord.find(legacy.id)).to have_attributes(
        filing_kind: "original",
        sequence_number: 1,
        amendment_track: "",
        lineage_preserved: false,
        confirmation_number: "W1-LEGACY"
      )
      expect(DatabaseIntegrity.verify!).to be(true)
    end
  ensure
    ActiveRecord::Base.connection_pool.connections.each(&:clear_cache!)
    PayrollFilingRecord.reset_column_information
  end

  it "refuses rollback once lineage_preserved or multi-attempt rows exist" do
    preserved = create_legacy_original(lineage_preserved: true, status: "rejected", resolved_at: 1.hour.ago)
    preserved.update!(superseded_at: 30.minutes.ago)
    replacement = create_legacy_original(
      sequence_number: 2,
      lineage_preserved: true,
      supersedes_filing_record: preserved,
      confirmation_number: "W1-ATTEMPT-2"
    )

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        validate_migration.suppress_messages { validate_migration.down }
      end
    end.to raise_error(ActiveRecord::IrreversibleMigration, /Lineage-preserved or multi-attempt payroll filing records exist/)

    expect do
      ApplicationRecord.transaction(requires_new: true) do
        add_migration.suppress_messages { add_migration.down }
      end
    end.to raise_error(ActiveRecord::IrreversibleMigration, /Lineage-preserved or multi-attempt payroll filing records exist/)

    expect(preserved.reload.superseded_at).to be_present
    expect(replacement.reload.sequence_number).to eq(2)
  ensure
    ActiveRecord::Base.connection_pool.connections.each(&:clear_cache!)
    PayrollFilingRecord.reset_column_information
  end
end
