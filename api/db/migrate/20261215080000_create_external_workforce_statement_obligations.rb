# frozen_string_literal: true

require_relative "support/external_workforce_statement_obligation_guards"

# Historical statements, batches, receipts, exclusions, late corrections, and
# open payroll obligations converted from an external workforce snapshot
# (p3.14, #887). Every converted row preserves original source IDs, original
# checksums, explicit disposition and reconciliation status, and database-level
# non-payable (payment_authority = false) read-only provenance.
#
# Zero-downtime DDL: disable_ddl_transaction! with short lock_timeout=5s
# transactions per table, NOT VALID foreign keys to existing tables validated
# in separate transactions so parent writers are never blocked across DDL, and
# rerun-safe existence checks throughout.
class CreateExternalWorkforceStatementObligations < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  SHA256_FORMAT = "'^[0-9a-f]{64}$'"
  SOURCE_RECORD_ID_FORMAT = "'^[a-z][a-z0-9_]{1,63}:[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'"
  SOURCE_ID_FORMAT = "'^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'"

  FOREIGN_KEYS = [
    { from: :external_workforce_statement_imports, to: :companies, options: { on_delete: :restrict } },
    {
      from: :external_workforce_statement_imports,
      to: :external_workforce_snapshots,
      options: {
        column: %i[external_workforce_snapshot_id company_id source_system],
        primary_key: %i[id company_id source_system],
        name: :fk_ext_wf_stmt_imports_snapshot,
        on_delete: :restrict
      }
    },
    {
      from: :external_workforce_statement_imports,
      to: :users,
      options: { column: :converted_by_user_id, on_delete: :restrict }
    },
    { from: :external_workforce_statement_records, to: :companies, options: { on_delete: :restrict } },
    {
      from: :external_workforce_statement_records,
      to: :external_workforce_snapshots,
      options: {
        column: %i[external_workforce_snapshot_id company_id source_system],
        primary_key: %i[id company_id source_system],
        name: :fk_ext_wf_stmt_records_snapshot,
        on_delete: :restrict
      }
    },
    {
      from: :external_workforce_statement_records,
      to: :external_workforce_snapshot_records,
      options: {
        column: %i[snapshot_record_id company_id],
        primary_key: %i[id company_id],
        name: :fk_ext_wf_stmt_records_snapshot_record,
        on_delete: :restrict
      }
    },
    {
      from: :external_workforce_statement_records,
      to: :employees,
      options: {
        column: %i[employee_id company_id],
        primary_key: %i[id company_id],
        name: :fk_ext_wf_stmt_records_employee,
        on_delete: :restrict
      }
    },
    {
      from: :external_workforce_statement_records,
      to: :pay_periods,
      options: {
        column: %i[pay_period_id company_id],
        primary_key: %i[id company_id],
        name: :fk_ext_wf_stmt_records_pay_period,
        on_delete: :restrict
      }
    },
    { from: :external_workforce_payroll_obligations, to: :companies, options: { on_delete: :restrict } },
    {
      from: :external_workforce_payroll_obligations,
      to: :external_workforce_snapshots,
      options: {
        column: %i[external_workforce_snapshot_id company_id source_system],
        primary_key: %i[id company_id source_system],
        name: :fk_ext_wf_obligations_snapshot,
        on_delete: :restrict
      }
    },
    {
      from: :external_workforce_payroll_obligations,
      to: :external_workforce_snapshot_records,
      options: {
        column: %i[snapshot_record_id company_id],
        primary_key: %i[id company_id],
        name: :fk_ext_wf_obligations_snapshot_record,
        on_delete: :restrict
      }
    },
    {
      from: :external_workforce_payroll_obligations,
      to: :employees,
      options: {
        column: %i[employee_id company_id],
        primary_key: %i[id company_id],
        name: :fk_ext_wf_obligations_employee,
        on_delete: :restrict
      }
    },
    {
      from: :external_workforce_payroll_obligations,
      to: :pay_periods,
      options: {
        column: %i[pay_period_id company_id],
        primary_key: %i[id company_id],
        name: :fk_ext_wf_obligations_pay_period,
        on_delete: :restrict
      }
    },
    {
      from: :external_workforce_payroll_obligations,
      to: :pay_periods,
      options: {
        column: %i[target_pay_period_id company_id],
        primary_key: %i[id company_id],
        name: :fk_ext_wf_obligations_target_pay_period,
        on_delete: :restrict
      }
    }
  ].freeze

  def up
    locked_step { create_statement_imports unless table_exists?(:external_workforce_statement_imports) }
    locked_step { create_statement_records unless table_exists?(:external_workforce_statement_records) }
    locked_step { create_payroll_obligations unless table_exists?(:external_workforce_payroll_obligations) }

    FOREIGN_KEYS.each do |fk|
      locked_step do
        add_foreign_key(fk[:from], fk[:to], **fk[:options], validate: false) unless find_foreign_key(fk)
      end
    end

    FOREIGN_KEYS.each do |fk|
      locked_step do
        existing = find_foreign_key(fk)
        validate_foreign_key(fk[:from], name: existing.name) if existing && !constraint_validated?(fk[:from], existing.name)
      end
    end

    locked_step do
      execute ExternalWorkforceStatementObligationGuards.schema_sql
      install_rls_policies(ExternalWorkforceStatementObligationGuards::TABLES)
    end
  end

  def down
    locked_step(bypass_rls: true) do
      ExternalWorkforceStatementObligationGuards.refuse_retained_evidence!(connection)

      drop_table :external_workforce_payroll_obligations, if_exists: true
      drop_table :external_workforce_statement_records, if_exists: true
      drop_table :external_workforce_statement_imports, if_exists: true
      execute "DROP FUNCTION IF EXISTS protect_external_workforce_payroll_obligations()"
      execute "DROP FUNCTION IF EXISTS protect_external_workforce_statement_records()"
      execute "DROP FUNCTION IF EXISTS protect_external_workforce_statement_imports()"
    end
  end

  private

  def locked_step(bypass_rls: false)
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off" if bypass_rls
      yield
    end
  end

  def create_statement_imports
    create_table :external_workforce_statement_imports do |t|
      t.bigint :company_id, null: false
      t.bigint :external_workforce_snapshot_id, null: false
      t.string :source_system, null: false
      t.string :status, null: false
      t.boolean :payment_authority, null: false, default: false
      t.integer :created_record_count, null: false, default: 0
      t.integer :preserved_record_count, null: false, default: 0
      t.integer :updated_record_count, null: false, default: 0
      t.integer :checksum_verified_count, null: false, default: 0
      t.integer :checksum_mismatch_count, null: false, default: 0
      t.jsonb :record_counts, null: false, default: {}
      t.jsonb :reconciliation_summary, null: false, default: {}
      t.bigint :converted_by_user_id, null: false
      t.datetime :started_at, null: false
      t.datetime :completed_at, null: false
      t.datetime :created_at, null: false

      t.index %i[company_id external_workforce_snapshot_id created_at],
        name: :idx_ext_wf_stmt_imports_snapshot_time
      t.index %i[company_id created_at], name: :idx_ext_wf_stmt_imports_company_time
      t.index :converted_by_user_id, name: :idx_ext_wf_stmt_imports_actor

      t.check_constraint "source_system IN ('aire')", name: :ext_wf_stmt_imports_source_check
      t.check_constraint "status IN ('completed', 'completed_with_mismatches', 'failed')",
        name: :ext_wf_stmt_imports_status_check
      t.check_constraint "payment_authority = false", name: :ext_wf_stmt_imports_no_pay_authority_check
      t.check_constraint "created_record_count >= 0 AND preserved_record_count >= 0 AND updated_record_count >= 0",
        name: :ext_wf_stmt_imports_counts_check
      t.check_constraint "checksum_verified_count >= 0 AND checksum_mismatch_count >= 0",
        name: :ext_wf_stmt_imports_checksum_counts_check
      t.check_constraint "jsonb_typeof(record_counts) = 'object'", name: :ext_wf_stmt_imports_record_counts_json_check
      t.check_constraint "jsonb_typeof(reconciliation_summary) = 'object'",
        name: :ext_wf_stmt_imports_summary_json_check
    end
  end

  def create_statement_records
    create_table :external_workforce_statement_records do |t|
      t.bigint :company_id, null: false
      t.bigint :external_workforce_snapshot_id, null: false
      t.bigint :snapshot_record_id, null: false
      t.string :source_system, null: false
      t.string :record_kind, null: false
      t.string :source_record_type, null: false
      t.string :source_record_id, null: false
      t.string :raw_source_id, null: false
      t.string :source_worker_id
      t.bigint :employee_id
      t.bigint :pay_period_id
      t.date :work_period_start
      t.date :work_period_end
      t.date :pay_date
      t.string :source_batch_public_id
      t.string :artifact_reference
      t.string :original_checksum, null: false
      t.string :source_embedded_checksum
      t.string :recomputed_checksum, null: false
      t.string :checksum_status, null: false
      t.string :disposition, null: false
      t.string :reconciliation_status, null: false
      t.text :disposition_reason
      t.jsonb :summary_evidence, null: false, default: {}
      t.boolean :payment_authority, null: false, default: false
      t.boolean :read_only_evidence, null: false, default: true
      t.datetime :reconciled_at, null: false
      t.timestamps

      # Retry-safe idempotency constraint across snapshots and concurrent runs.
      t.index %i[company_id source_system record_kind source_record_id], unique: true,
        name: :idx_ext_wf_stmt_records_idempotency
      t.index %i[company_id employee_id pay_period_id],
        where: "employee_id IS NOT NULL", name: :idx_ext_wf_stmt_records_employee_period
      t.index %i[company_id employee_id work_period_start work_period_end],
        where: "employee_id IS NOT NULL", name: :idx_ext_wf_stmt_records_employee_dates
      t.index %i[company_id external_workforce_snapshot_id record_kind],
        name: :idx_ext_wf_stmt_records_snapshot_kind
      t.index %i[company_id record_kind disposition], name: :idx_ext_wf_stmt_records_kind_disposition
      t.index %i[company_id checksum_status], name: :idx_ext_wf_stmt_records_checksum_status
      t.index %i[company_id source_batch_public_id],
        where: "source_batch_public_id IS NOT NULL", name: :idx_ext_wf_stmt_records_batch
      t.index %i[snapshot_record_id company_id], name: :idx_ext_wf_stmt_records_snapshot_record

      t.check_constraint "source_system IN ('aire')", name: :ext_wf_stmt_records_source_check
      t.check_constraint <<~SQL.squish, name: :ext_wf_stmt_records_kind_check
        record_kind IN ('original_statement', 'payroll_batch', 'payroll_receipt', 'batch_exclusion', 'late_correction')
      SQL
      t.check_constraint "source_record_type ~ '^[a-z][a-z0-9_]{1,63}$'", name: :ext_wf_stmt_records_type_check
      t.check_constraint "source_record_id ~ #{SOURCE_RECORD_ID_FORMAT}", name: :ext_wf_stmt_records_source_id_check
      t.check_constraint "raw_source_id ~ #{SOURCE_ID_FORMAT}", name: :ext_wf_stmt_records_raw_id_check
      t.check_constraint "source_worker_id IS NULL OR source_worker_id ~ #{SOURCE_ID_FORMAT}",
        name: :ext_wf_stmt_records_worker_id_check
      t.check_constraint "work_period_start IS NULL OR work_period_end IS NULL OR work_period_end >= work_period_start",
        name: :ext_wf_stmt_records_period_order_check
      t.check_constraint "original_checksum ~ #{SHA256_FORMAT}", name: :ext_wf_stmt_records_orig_sha_check
      t.check_constraint "recomputed_checksum ~ #{SHA256_FORMAT}", name: :ext_wf_stmt_records_recomp_sha_check
      t.check_constraint "source_embedded_checksum IS NULL OR source_embedded_checksum ~ #{SHA256_FORMAT}",
        name: :ext_wf_stmt_records_embedded_sha_check
      t.check_constraint "checksum_status IN ('verified', 'mismatch')", name: :ext_wf_stmt_records_checksum_status_check
      t.check_constraint "disposition IN ('converted', 'unresolved_employee', 'excluded', 'pending_review', 'checksum_mismatch')",
        name: :ext_wf_stmt_records_disposition_check
      t.check_constraint "reconciliation_status IN ('reconciled', 'pending_review', 'checksum_mismatch')",
        name: :ext_wf_stmt_records_reconciliation_check
      t.check_constraint "(checksum_status = 'mismatch') = (disposition = 'checksum_mismatch' AND reconciliation_status = 'checksum_mismatch')",
        name: :ext_wf_stmt_records_mismatch_consistency_check
      t.check_constraint "disposition <> 'unresolved_employee' OR employee_id IS NULL",
        name: :ext_wf_stmt_records_unresolved_employee_check
      t.check_constraint "jsonb_typeof(summary_evidence) = 'object'", name: :ext_wf_stmt_records_summary_json_check
      t.check_constraint "payment_authority = false", name: :ext_wf_stmt_records_no_pay_authority_check
      t.check_constraint "read_only_evidence = true", name: :ext_wf_stmt_records_read_only_check
    end
  end

  def create_payroll_obligations
    create_table :external_workforce_payroll_obligations do |t|
      t.bigint :company_id, null: false
      t.bigint :external_workforce_snapshot_id, null: false
      t.bigint :snapshot_record_id, null: false
      t.string :source_system, null: false
      t.string :obligation_kind, null: false
      t.string :source_record_type, null: false
      t.string :source_record_id, null: false
      t.string :raw_source_id, null: false
      t.string :source_worker_id
      t.bigint :employee_id
      t.bigint :pay_period_id
      t.bigint :target_pay_period_id
      t.date :work_period_start
      t.date :work_period_end
      t.date :original_work_date
      t.date :action_due_on
      t.string :obligation_status, null: false
      t.string :destination_kind
      t.decimal :hours, precision: 10, scale: 2
      t.integer :amount_cents
      t.string :original_checksum, null: false
      t.string :source_embedded_checksum
      t.string :recomputed_checksum, null: false
      t.string :checksum_status, null: false
      t.string :disposition, null: false
      t.string :reconciliation_status, null: false
      t.text :disposition_reason
      t.jsonb :evidence_summary, null: false, default: {}
      t.boolean :payment_authority, null: false, default: false
      t.boolean :read_only_evidence, null: false, default: true
      t.datetime :reconciled_at, null: false
      t.timestamps

      # Retry-safe idempotency constraint across snapshots and concurrent runs.
      t.index %i[company_id source_system source_record_id], unique: true,
        name: :idx_ext_wf_obligations_idempotency
      t.index %i[company_id employee_id pay_period_id],
        where: "employee_id IS NOT NULL", name: :idx_ext_wf_obligations_employee_period
      t.index %i[company_id employee_id work_period_start work_period_end],
        where: "employee_id IS NOT NULL", name: :idx_ext_wf_obligations_employee_dates
      t.index %i[company_id external_workforce_snapshot_id obligation_kind],
        name: :idx_ext_wf_obligations_snapshot_kind
      t.index %i[company_id obligation_status], name: :idx_ext_wf_obligations_status
      t.index %i[company_id disposition], name: :idx_ext_wf_obligations_disposition
      t.index %i[company_id checksum_status], name: :idx_ext_wf_obligations_checksum_status
      t.index %i[snapshot_record_id company_id], name: :idx_ext_wf_obligations_snapshot_record

      t.check_constraint "source_system IN ('aire')", name: :ext_wf_obligations_source_check
      t.check_constraint <<~SQL.squish, name: :ext_wf_obligations_kind_check
        obligation_kind IN ('open_settlement_case', 'pending_payment_attestation', 'unissued_manual_allocation',
          'excluded_hours_obligation', 'open_statement_request')
      SQL
      t.check_constraint "source_record_type ~ '^[a-z][a-z0-9_]{1,63}$'", name: :ext_wf_obligations_type_check
      t.check_constraint "source_record_id ~ #{SOURCE_RECORD_ID_FORMAT}", name: :ext_wf_obligations_source_id_check
      t.check_constraint "raw_source_id ~ #{SOURCE_ID_FORMAT}", name: :ext_wf_obligations_raw_id_check
      t.check_constraint "source_worker_id IS NULL OR source_worker_id ~ #{SOURCE_ID_FORMAT}",
        name: :ext_wf_obligations_worker_id_check
      t.check_constraint "work_period_start IS NULL OR work_period_end IS NULL OR work_period_end >= work_period_start",
        name: :ext_wf_obligations_period_order_check
      t.check_constraint <<~SQL.squish, name: :ext_wf_obligations_status_check
        obligation_status IN ('open', 'routed_to_next_period', 'pending_evidence', 'committed_unissued',
          'pending_review', 'settled', 'not_payable', 'superseded')
      SQL
      t.check_constraint "destination_kind IS NULL OR destination_kind IN ('unassigned', 'regular', 'supplemental', 'not_payable')",
        name: :ext_wf_obligations_destination_check
      t.check_constraint "hours IS NULL OR hours >= 0", name: :ext_wf_obligations_hours_check
      t.check_constraint "original_checksum ~ #{SHA256_FORMAT}", name: :ext_wf_obligations_orig_sha_check
      t.check_constraint "recomputed_checksum ~ #{SHA256_FORMAT}", name: :ext_wf_obligations_recomp_sha_check
      t.check_constraint "source_embedded_checksum IS NULL OR source_embedded_checksum ~ #{SHA256_FORMAT}",
        name: :ext_wf_obligations_embedded_sha_check
      t.check_constraint "checksum_status IN ('verified', 'mismatch')", name: :ext_wf_obligations_checksum_status_check
      t.check_constraint "disposition IN ('converted', 'unresolved_employee', 'excluded', 'pending_review', 'checksum_mismatch')",
        name: :ext_wf_obligations_disposition_check
      t.check_constraint "reconciliation_status IN ('reconciled', 'pending_review', 'checksum_mismatch')",
        name: :ext_wf_obligations_reconciliation_check
      t.check_constraint "(checksum_status = 'mismatch') = (disposition = 'checksum_mismatch' AND reconciliation_status = 'checksum_mismatch')",
        name: :ext_wf_obligations_mismatch_consistency_check
      t.check_constraint "disposition <> 'unresolved_employee' OR employee_id IS NULL",
        name: :ext_wf_obligations_unresolved_employee_check
      t.check_constraint "jsonb_typeof(evidence_summary) = 'object'", name: :ext_wf_obligations_summary_json_check
      t.check_constraint "payment_authority = false", name: :ext_wf_obligations_no_pay_authority_check
      t.check_constraint "read_only_evidence = true", name: :ext_wf_obligations_read_only_check
    end
  end

  def find_foreign_key(fk)
    expected_name = fk[:options][:name]&.to_s
    expected_columns = Array(fk[:options][:column] || :"#{fk[:to].to_s.singularize}_id").map(&:to_s)
    connection.foreign_keys(fk[:from]).find do |existing|
      if expected_name
        existing.name == expected_name
      else
        existing.to_table == fk[:to].to_s && Array(existing.column).map(&:to_s) == expected_columns
      end
    end
  end

  def constraint_validated?(table, name)
    connection.select_value(<<~SQL.squish) == true
      SELECT convalidated FROM pg_constraint
      WHERE conrelid = #{connection.quote(table.to_s)}::regclass
        AND conname = #{connection.quote(name.to_s)}
    SQL
  end

  def install_rls_policies(tables)
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    tables.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
