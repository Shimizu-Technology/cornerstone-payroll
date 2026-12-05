# frozen_string_literal: true

# M4.5 p1.02 concurrent index migration: builds all lineage lookup and partial
# unique indexes outside a locking transaction so live filing traffic is not
# blocked during index builds.
class AddPayrollFilingRecordLineageIndexes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TENANT_KEY_INDEXES = [
    [ :payroll_filing_records, %i[id company_id], { unique: true, name: "idx_payroll_filing_records_tenant_key" } ],
    [ :client_documents, %i[id company_id], { unique: true, name: "idx_client_documents_readiness_tenant_key" } ]
  ].freeze

  LINEAGE_INDEXES = [
    [ :payroll_filing_records, :supersedes_filing_record_id,
      { name: "idx_payroll_filings_supersedes_record", where: "supersedes_filing_record_id IS NOT NULL" } ],
    [ :payroll_filing_records, :effective_baseline_filing_record_id,
      { name: "idx_payroll_filings_effective_baseline", where: "effective_baseline_filing_record_id IS NOT NULL" } ],
    [ :payroll_filing_records, :external_original_document_id,
      { name: "idx_payroll_filings_external_original_doc", where: "external_original_document_id IS NOT NULL" } ],
    [ :payroll_filing_records, %i[company_id correction_group_id],
      { name: "idx_payroll_filings_correction_group", where: "correction_group_id IS NOT NULL" } ],
    [ :payroll_filing_records, %i[company_id filing_type tax_year agency],
      { unique: true, where: "quarter IS NULL AND filing_kind = 'original' AND status <> 'rejected' AND superseded_at IS NULL",
        name: "idx_payroll_filings_active_original_annual" } ],
    [ :payroll_filing_records, %i[company_id filing_type tax_year quarter],
      { unique: true, where: "quarter IS NOT NULL AND filing_kind = 'original' AND status <> 'rejected' AND superseded_at IS NULL",
        name: "idx_payroll_filings_active_original_quarterly" } ],
    [ :payroll_filing_records, %i[company_id filing_type tax_year agency filing_kind amendment_track sequence_number],
      { unique: true, where: "quarter IS NULL", name: "idx_payroll_filings_sequence_annual" } ],
    [ :payroll_filing_records, %i[company_id filing_type tax_year quarter filing_kind amendment_track sequence_number],
      { unique: true, where: "quarter IS NOT NULL", name: "idx_payroll_filings_sequence_quarterly" } ],
    [ :payroll_filing_records, %i[company_id supersedes_filing_record_id agency amendment_track],
      { unique: true, where: "supersedes_filing_record_id IS NOT NULL AND status <> 'rejected'",
        name: "idx_payroll_filings_non_forking_parent" } ],
    [ :payroll_filing_records, %i[company_id filing_type tax_year agency amendment_track],
      { unique: true, where: "quarter IS NULL AND filing_kind = 'amendment' AND status = 'submitted'",
        name: "idx_payroll_filings_inflight_amendment_annual" } ],
    [ :payroll_filing_records, %i[company_id filing_type tax_year quarter amendment_track],
      { unique: true, where: "quarter IS NOT NULL AND filing_kind = 'amendment' AND status = 'submitted'",
        name: "idx_payroll_filings_inflight_amendment_quarterly" } ]
  ].freeze

  def up
    (TENANT_KEY_INDEXES + LINEAGE_INDEXES).each do |table, columns, options|
      ensure_concurrent_index(table, columns, **options)
    end
  end

  def down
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

    LINEAGE_INDEXES.reverse_each do |table, _columns, options|
      remove_index table, name: options.fetch(:name), algorithm: :concurrently, if_exists: true
    end
  end

  private

  def ensure_concurrent_index(table, columns, name:, **options)
    if invalid_index?(name)
      remove_index table, name: name, algorithm: :concurrently, if_exists: true
    end

    add_index table, columns, **options, name: name, algorithm: :concurrently, if_not_exists: true
  end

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
