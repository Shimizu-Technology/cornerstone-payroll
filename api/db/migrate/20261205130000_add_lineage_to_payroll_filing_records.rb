# frozen_string_literal: true

# M4.5 p1.02: adds additive lineage columns on payroll_filing_records, exact
# request-target columns on payroll_filing_events, and NOT VALID check
# constraints under a bounded lock_timeout. Concurrent indexes are built in
# 20261205130050 so live filing traffic is not blocked by index builds, and
# composite tenant FKs, validations, triggers, and legacy index removal happen
# in 20261205130100.
class AddLineageToPayrollFilingRecords < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :payroll_filing_records, :filing_kind, :string, default: "original", null: false
    add_column :payroll_filing_records, :sequence_number, :integer, default: 1, null: false
    add_column :payroll_filing_records, :amendment_track, :string, default: "", null: false
    add_column :payroll_filing_records, :lineage_preserved, :boolean, default: false, null: false
    add_column :payroll_filing_records, :superseded_at, :datetime
    add_column :payroll_filing_records, :correction_group_id, :string, limit: 36
    add_column :payroll_filing_records, :supersedes_filing_record_id, :bigint
    add_column :payroll_filing_records, :effective_baseline_filing_record_id, :bigint
    add_column :payroll_filing_records, :external_original_reference, :jsonb
    add_column :payroll_filing_records, :external_original_document_id, :bigint

    add_column :payroll_filing_events, :request_target_record_id, :bigint
    add_column :payroll_filing_events, :request_target_omitted, :boolean, default: false, null: false

    add_check_constraint :payroll_filing_records,
      "filing_kind IN ('original', 'amendment')",
      name: "payroll_filing_records_filing_kind",
      validate: false
    add_check_constraint :payroll_filing_records,
      "sequence_number >= 1",
      name: "payroll_filing_records_sequence_number",
      validate: false
    add_check_constraint :payroll_filing_records,
      "amendment_track = '' OR (filing_type = 'federal_941' AND filing_kind = 'amendment' AND amendment_track IN ('adjustment', 'claim'))",
      name: "payroll_filing_records_amendment_track",
      validate: false
    add_check_constraint :payroll_filing_records,
      "supersedes_filing_record_id IS NULL OR supersedes_filing_record_id <> id",
      name: "payroll_filing_records_no_self_supersede",
      validate: false
    add_check_constraint :payroll_filing_records,
      "filing_kind <> 'amendment' OR supersedes_filing_record_id IS NOT NULL OR external_original_reference IS NOT NULL",
      name: "payroll_filing_records_amendment_origin",
      validate: false
    add_check_constraint :payroll_filing_records,
      "NOT (filing_kind = 'original' AND sequence_number > 1) OR supersedes_filing_record_id IS NOT NULL",
      name: "payroll_filing_records_replacement_original_parent",
      validate: false
    add_check_constraint :payroll_filing_records,
      "(filing_kind = 'original' AND sequence_number = 1 AND superseded_at IS NULL) OR lineage_preserved = true",
      name: "payroll_filing_records_lineage_preserved_required",
      validate: false

    add_check_constraint :payroll_filing_events,
      "NOT (request_target_omitted AND request_target_record_id IS NOT NULL)",
      name: "payroll_filing_events_request_target_consistency",
      validate: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE payroll_filing_records IN ACCESS EXCLUSIVE MODE"

    has_lineage = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM payroll_filing_records
        WHERE filing_kind <> 'original'
          OR sequence_number <> 1
          OR amendment_track <> ''
          OR lineage_preserved = true
          OR superseded_at IS NOT NULL
          OR correction_group_id IS NOT NULL
          OR supersedes_filing_record_id IS NOT NULL
          OR effective_baseline_filing_record_id IS NOT NULL
          OR external_original_reference IS NOT NULL
          OR external_original_document_id IS NOT NULL
      )
    SQL
    if has_lineage
      raise ActiveRecord::IrreversibleMigration,
        "Lineage-preserved or multi-attempt payroll filing records exist and must be retained. Roll back only to a lineage-aware build, or fix forward."
    end

    remove_check_constraint :payroll_filing_events, name: "payroll_filing_events_request_target_consistency"

    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_lineage_preserved_required"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_replacement_original_parent"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_amendment_origin"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_no_self_supersede"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_amendment_track"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_sequence_number"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_filing_kind"

    remove_column :payroll_filing_events, :request_target_omitted
    remove_column :payroll_filing_events, :request_target_record_id

    remove_column :payroll_filing_records, :external_original_document_id
    remove_column :payroll_filing_records, :external_original_reference
    remove_column :payroll_filing_records, :effective_baseline_filing_record_id
    remove_column :payroll_filing_records, :supersedes_filing_record_id
    remove_column :payroll_filing_records, :correction_group_id
    remove_column :payroll_filing_records, :superseded_at
    remove_column :payroll_filing_records, :lineage_preserved
    remove_column :payroll_filing_records, :amendment_track
    remove_column :payroll_filing_records, :sequence_number
    remove_column :payroll_filing_records, :filing_kind
  end
end
