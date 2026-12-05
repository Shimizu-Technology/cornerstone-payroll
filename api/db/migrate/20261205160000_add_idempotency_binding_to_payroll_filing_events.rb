# frozen_string_literal: true

# M4.5 p1.03: adds full-target idempotency binding columns and NOT VALID check
# constraints to payroll_filing_events under a bounded lock_timeout. Concurrent
# index creation runs in 20261205160050 and constraint validation + lineage
# trigger refinement run in 20261205160100.
class AddIdempotencyBindingToPayrollFilingEvents < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :payroll_filing_events, :request_filing_kind, :string, default: "original", null: false
    add_column :payroll_filing_events, :request_amendment_track, :string, default: "", null: false
    add_column :payroll_filing_events, :request_expected_head_id, :bigint
    add_column :payroll_filing_events, :request_expected_effective_baseline_id, :bigint
    add_column :payroll_filing_events, :request_sequence_number, :integer
    add_column :payroll_filing_events, :correction_record_type, :string
    add_column :payroll_filing_events, :correction_record_id, :bigint
    add_column :payroll_filing_events, :request_external_original_reference, :jsonb
    add_column :payroll_filing_events, :request_external_original_document_id, :bigint
    add_column :payroll_filing_events, :request_occurred_at_omitted, :boolean, default: false, null: false
    add_column :payroll_filing_events, :request_correction_group_id, :string, limit: 36
    add_column :payroll_filing_events, :request_evidence_digest, :string

    add_check_constraint :payroll_filing_events,
      "request_filing_kind IN ('original', 'amendment')",
      name: "payroll_filing_events_request_filing_kind",
      validate: false
    add_check_constraint :payroll_filing_events,
      "request_amendment_track IN ('', 'adjustment', 'claim')",
      name: "payroll_filing_events_request_amendment_track",
      validate: false
    add_check_constraint :payroll_filing_events,
      "request_sequence_number IS NULL OR request_sequence_number >= 1",
      name: "payroll_filing_events_request_sequence_number",
      validate: false
    add_check_constraint :payroll_filing_events,
      "(correction_record_type IS NULL AND correction_record_id IS NULL) OR (correction_record_type IS NOT NULL AND correction_record_id IS NOT NULL)",
      name: "payroll_filing_events_correction_record_pair",
      validate: false
    add_check_constraint :payroll_filing_events,
      "correction_record_type IS NULL OR correction_record_type IN ('W2cCorrectionBatch', 'Form941xCorrection')",
      name: "payroll_filing_events_correction_record_type",
      validate: false
    add_check_constraint :payroll_filing_events,
      "request_evidence_digest IS NULL OR request_evidence_digest ~ '^[0-9a-f]{64}$'",
      name: "payroll_filing_events_request_evidence_digest",
      validate: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    remove_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_evidence_digest"
    remove_check_constraint :payroll_filing_events, name: "payroll_filing_events_correction_record_type"
    remove_check_constraint :payroll_filing_events, name: "payroll_filing_events_correction_record_pair"
    remove_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_sequence_number"
    remove_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_amendment_track"
    remove_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_filing_kind"

    remove_column :payroll_filing_events, :request_evidence_digest
    remove_column :payroll_filing_events, :request_correction_group_id
    remove_column :payroll_filing_events, :request_occurred_at_omitted
    remove_column :payroll_filing_events, :request_external_original_document_id
    remove_column :payroll_filing_events, :request_external_original_reference
    remove_column :payroll_filing_events, :correction_record_id
    remove_column :payroll_filing_events, :correction_record_type
    remove_column :payroll_filing_events, :request_sequence_number
    remove_column :payroll_filing_events, :request_expected_effective_baseline_id
    remove_column :payroll_filing_events, :request_expected_head_id
    remove_column :payroll_filing_events, :request_amendment_track
    remove_column :payroll_filing_events, :request_filing_kind
  end
end
