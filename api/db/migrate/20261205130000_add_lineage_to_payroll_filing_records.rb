# frozen_string_literal: true

# M4.5 p1.02: adds additive lineage columns, composite tenant foreign keys,
# NOT VALID check constraints, and staged partial/composite unique indexes to
# payroll_filing_records while keeping the two legacy unconditional identity
# indexes in place until the companion migration validates constraints and
# swaps the indexes.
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

    add_index :payroll_filing_records, :supersedes_filing_record_id,
      name: "idx_payroll_filings_supersedes_record",
      where: "supersedes_filing_record_id IS NOT NULL"
    add_index :payroll_filing_records, :effective_baseline_filing_record_id,
      name: "idx_payroll_filings_effective_baseline",
      where: "effective_baseline_filing_record_id IS NOT NULL"
    add_index :payroll_filing_records, :external_original_document_id,
      name: "idx_payroll_filings_external_original_doc",
      where: "external_original_document_id IS NOT NULL"
    add_index :payroll_filing_records, %i[company_id correction_group_id],
      name: "idx_payroll_filings_correction_group",
      where: "correction_group_id IS NOT NULL"

    add_foreign_key :payroll_filing_records, :payroll_filing_records,
      column: %i[supersedes_filing_record_id company_id],
      primary_key: %i[id company_id],
      name: "fk_payroll_filing_records_supersedes_tenant",
      on_delete: :restrict,
      validate: false
    add_foreign_key :payroll_filing_records, :payroll_filing_records,
      column: %i[effective_baseline_filing_record_id company_id],
      primary_key: %i[id company_id],
      name: "fk_payroll_filing_records_effective_baseline_tenant",
      on_delete: :restrict,
      validate: false
    add_foreign_key :payroll_filing_records, :client_documents,
      column: %i[external_original_document_id company_id],
      primary_key: %i[id company_id],
      name: "fk_payroll_filing_records_external_original_doc_tenant",
      on_delete: :restrict,
      validate: false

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
      "(filing_kind = 'original' AND sequence_number = 1) OR lineage_preserved = true",
      name: "payroll_filing_records_lineage_preserved_required",
      validate: false

    # Staged partial/composite unique indexes (created before dropping legacy
    # unconditional identity indexes in the companion migration).
    add_index :payroll_filing_records,
      %i[company_id filing_type tax_year agency],
      unique: true,
      where: "quarter IS NULL AND filing_kind = 'original' AND status <> 'rejected' AND superseded_at IS NULL",
      name: "idx_payroll_filings_active_original_annual"
    add_index :payroll_filing_records,
      %i[company_id filing_type tax_year quarter],
      unique: true,
      where: "quarter IS NOT NULL AND filing_kind = 'original' AND status <> 'rejected' AND superseded_at IS NULL",
      name: "idx_payroll_filings_active_original_quarterly"

    add_index :payroll_filing_records,
      %i[company_id filing_type tax_year agency filing_kind amendment_track sequence_number],
      unique: true,
      where: "quarter IS NULL",
      name: "idx_payroll_filings_sequence_annual"
    add_index :payroll_filing_records,
      %i[company_id filing_type tax_year quarter filing_kind amendment_track sequence_number],
      unique: true,
      where: "quarter IS NOT NULL",
      name: "idx_payroll_filings_sequence_quarterly"

    add_index :payroll_filing_records,
      %i[company_id supersedes_filing_record_id agency amendment_track],
      unique: true,
      where: "supersedes_filing_record_id IS NOT NULL AND status <> 'rejected'",
      name: "idx_payroll_filings_non_forking_parent"

    add_index :payroll_filing_records,
      %i[company_id filing_type tax_year agency amendment_track],
      unique: true,
      where: "quarter IS NULL AND filing_kind = 'amendment' AND status = 'submitted'",
      name: "idx_payroll_filings_inflight_amendment_annual"
    add_index :payroll_filing_records,
      %i[company_id filing_type tax_year quarter amendment_track],
      unique: true,
      where: "quarter IS NOT NULL AND filing_kind = 'amendment' AND status = 'submitted'",
      name: "idx_payroll_filings_inflight_amendment_quarterly"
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
        "Lineage-preserved or multi-attempt payroll filing records exist and must be retained. Roll back at the application layer."
    end

    remove_index :payroll_filing_records, name: "idx_payroll_filings_inflight_amendment_quarterly"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_inflight_amendment_annual"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_non_forking_parent"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_sequence_quarterly"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_sequence_annual"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_active_original_quarterly"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_active_original_annual"

    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_lineage_preserved_required"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_replacement_original_parent"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_amendment_origin"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_no_self_supersede"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_amendment_track"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_sequence_number"
    remove_check_constraint :payroll_filing_records, name: "payroll_filing_records_filing_kind"

    remove_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_external_original_doc_tenant"
    remove_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_effective_baseline_tenant"
    remove_foreign_key :payroll_filing_records, name: "fk_payroll_filing_records_supersedes_tenant"

    remove_index :payroll_filing_records, name: "idx_payroll_filings_correction_group"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_external_original_doc"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_effective_baseline"
    remove_index :payroll_filing_records, name: "idx_payroll_filings_supersedes_record"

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
