# frozen_string_literal: true

# Historical Cornerstone Tax staff time, staged in Payroll for reconciliation
# (p2.06). An authorized read-only export from Tax arrives as a manifest and
# checksummed chunks:
#
# - timekeeping_history_imports: one per Tax export, with its manifest, the
#   checksum of every chunk, and a durable cursor so an interrupted import
#   resumes where it stopped and a repeated chunk changes nothing.
# - timekeeping_history_entry_revisions: each revision of a Tax time entry as
#   recorded, with its splits, review states and mapping ids. Append-only; a
#   later correction is a new revision beside the earlier one.
# - timekeeping_history_exports: Tax's saved exports (checksum, entries,
#   stale state), append-only snapshots.
# - timekeeping_history_practice_references: the Tax return and operation
#   task each entry was linked to, so the reference opens in Tax.
# - timekeeping_history_reconciliation_items: what did not reconcile (unmapped
#   staff or clients, splits that don't add up, held corrections), kept
#   visible until an authorized person records a disposition.
#
# Nothing here is approved, billable or payable time.
require_relative "support/timekeeping_staff_time_history_guards"

class CreateTimekeepingStaffTimeHistory < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_history_imports
    timekeeping_history_entry_revisions
    timekeeping_history_exports
    timekeeping_history_practice_references
    timekeeping_history_reconciliation_items
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_imports
    create_entry_revisions
    create_exports
    create_practice_references
    create_reconciliation_items
    execute TimekeepingStaffTimeHistoryGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_history_imports)")
      raise ActiveRecord::IrreversibleMigration,
        "Imported staff time history must be retained. Roll back the application code and keep these tables."
    end

    TABLES.reverse_each { |table| drop_table table }
    execute "DROP FUNCTION IF EXISTS prevent_timekeeping_history_evidence_mutation()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_history_import_identity()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_history_item_identity()"
  end

  private

  def create_imports
    create_table :timekeeping_history_imports do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :source_instance, null: false, default: "cornerstone_tax"
      t.string :export_id, null: false
      t.string :manifest_checksum, null: false
      t.jsonb :manifest, null: false
      t.date :range_start, null: false
      t.date :range_end, null: false
      t.integer :chunk_count, null: false
      # The next chunk to apply; chunks before it are in applied_chunks with their checksums.
      t.integer :next_chunk, null: false, default: 0
      t.jsonb :applied_chunks, null: false, default: {}
      # stopped: an authorized person ended an unfinished import so another can
      # start; the chunks it applied stay.
      t.string :status, null: false, default: "in_progress"
      t.jsonb :counts, null: false, default: {}
      t.jsonb :reconciliation, null: false, default: {}
      t.integer :failed_attempts, null: false, default: 0
      t.string :last_error_code
      t.string :last_error_message, limit: 500
      t.datetime :last_failed_at
      t.references :started_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :completed_at
      t.references :stopped_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :stopped_at
      t.text :stop_reason
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_history_imports_tenant_key
      t.index %i[company_id source_instance export_id], unique: true, name: :idx_tk_history_imports_export
      # One import at a time per company, so every history write is serialized on that row.
      t.index %i[company_id], unique: true, where: "status = 'in_progress'", name: :idx_tk_history_imports_one_in_progress
      t.check_constraint "status IN ('in_progress', 'completed', 'stopped')", name: :tk_history_imports_status_check
      t.check_constraint "manifest_checksum ~ '^[0-9a-f]{64}$'", name: :tk_history_imports_checksum_check
      t.check_constraint "export_id ~ '^[A-Za-z0-9._:-]{1,128}$'", name: :tk_history_imports_export_id_check
      t.check_constraint "chunk_count BETWEEN 1 AND 10000", name: :tk_history_imports_chunk_count_check
      t.check_constraint "next_chunk BETWEEN 0 AND chunk_count", name: :tk_history_imports_cursor_check
      t.check_constraint "range_end >= range_start", name: :tk_history_imports_range_check
      t.check_constraint "(status = 'completed') = (completed_at IS NOT NULL) AND (status <> 'completed' OR next_chunk = chunk_count)",
        name: :tk_history_imports_completion_check
      t.check_constraint "(status = 'stopped') = (stopped_at IS NOT NULL) AND (stopped_at IS NULL) = (stopped_by_user_id IS NULL) AND " \
                         "(stopped_at IS NULL OR char_length(btrim(stop_reason)) BETWEEN 1 AND 500)",
        name: :tk_history_imports_stop_check
    end
  end

  def create_entry_revisions
    create_table :timekeeping_history_entry_revisions do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :import_id, null: false
      t.integer :chunk_index, null: false
      t.string :source_instance, null: false, default: "cornerstone_tax"
      t.bigint :source_entry_id, null: false
      t.integer :source_revision, null: false
      t.string :payload_checksum, null: false
      # accepted: part of the history. held: a change to locked or exported time
      # that arrived without an authorized correction; kept as evidence, not used
      # until someone accepts it.
      t.string :acceptance, null: false, default: "accepted"
      t.bigint :tax_user_id
      t.string :staff_role
      t.date :work_date, null: false
      t.datetime :clock_in_at
      t.datetime :clock_out_at
      t.integer :recorded_minutes, null: false
      t.integer :break_minutes
      t.string :entry_method
      t.string :entry_status
      t.string :approval_status
      t.string :overtime_status
      t.bigint :client_source_id
      t.bigint :category_source_id
      t.bigint :task_source_id
      t.bigint :tax_return_id
      t.string :period_type
      t.date :period_start
      t.datetime :locked_at
      t.datetime :source_updated_at
      t.jsonb :allocations, null: false, default: []
      t.jsonb :correction
      t.jsonb :source_record, null: false
      t.datetime :created_at, null: false

      t.index %i[company_id source_instance source_entry_id source_revision], unique: true, name: :idx_tk_history_revisions_source
      t.index %i[company_id work_date], name: :idx_tk_history_revisions_company_date
      t.index %i[company_id tax_user_id], name: :idx_tk_history_revisions_user
      t.index %i[import_id company_id], name: :idx_tk_history_revisions_import
      t.check_constraint "acceptance IN ('accepted', 'held')", name: :tk_history_revisions_acceptance_check
      t.check_constraint "payload_checksum ~ '^[0-9a-f]{64}$'", name: :tk_history_revisions_checksum_check
      t.check_constraint "recorded_minutes BETWEEN 0 AND 6000", name: :tk_history_revisions_minutes_check
      t.check_constraint "source_revision >= 0", name: :tk_history_revisions_revision_check
      t.check_constraint "jsonb_typeof(allocations) = 'array'", name: :tk_history_revisions_allocations_check
      t.check_constraint "(period_type IS NULL) = (period_start IS NULL)", name: :tk_history_revisions_period_check
      # Tax ids are positive bigints.
      t.check_constraint "source_entry_id > 0 AND (tax_user_id IS NULL OR tax_user_id > 0) AND " \
                         "(client_source_id IS NULL OR client_source_id > 0) AND (category_source_id IS NULL OR category_source_id > 0) AND " \
                         "(task_source_id IS NULL OR task_source_id > 0) AND (tax_return_id IS NULL OR tax_return_id > 0)",
        name: :tk_history_revisions_ids_check
      t.check_constraint "break_minutes IS NULL OR break_minutes >= 0", name: :tk_history_revisions_break_check
    end
    add_import_foreign_key :timekeeping_history_entry_revisions
  end

  def create_exports
    create_table :timekeeping_history_exports do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :import_id, null: false
      t.string :source_instance, null: false, default: "cornerstone_tax"
      t.string :public_id, null: false
      t.string :export_type, null: false
      # Tax's own checksum of the saved export; the snapshot checksum covers this
      # whole row, so a later stale or state change is a new snapshot.
      t.string :tax_checksum, null: false
      t.string :snapshot_checksum, null: false
      t.string :state, null: false
      t.string :readiness_status
      t.boolean :protects_entries, null: false, default: false
      t.date :start_date, null: false
      t.date :end_date, null: false
      t.datetime :generated_at, null: false
      t.datetime :stale_at
      t.text :stale_reason
      t.bigint :entry_ids, array: true, null: false, default: []
      t.jsonb :summary, null: false, default: {}
      t.jsonb :source_record, null: false
      t.datetime :created_at, null: false

      t.index %i[company_id source_instance public_id snapshot_checksum], unique: true, name: :idx_tk_history_exports_snapshot
      t.index %i[company_id public_id], name: :idx_tk_history_exports_public_id
      t.index %i[import_id company_id], name: :idx_tk_history_exports_import
      t.check_constraint "snapshot_checksum ~ '^[0-9a-f]{64}$'", name: :tk_history_exports_checksum_check
      t.check_constraint "end_date >= start_date", name: :tk_history_exports_range_check
      t.check_constraint "char_length(public_id) BETWEEN 1 AND 193", name: :tk_history_exports_public_id_check
      t.check_constraint "0 < ALL(entry_ids)", name: :tk_history_exports_entry_ids_check
    end
    add_import_foreign_key :timekeeping_history_exports
  end

  def create_practice_references
    create_table :timekeeping_history_practice_references do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :import_id, null: false
      t.string :source_instance, null: false, default: "cornerstone_tax"
      t.string :kind, null: false
      t.bigint :source_ref_id, null: false
      t.bigint :source_entry_id, null: false
      t.bigint :client_source_id
      t.string :label
      t.string :ref_status
      t.datetime :created_at, null: false

      t.index %i[company_id source_instance kind source_ref_id source_entry_id], unique: true, name: :idx_tk_history_references_source
      t.index %i[company_id source_instance source_entry_id], name: :idx_tk_history_references_entry
      t.index %i[import_id company_id], name: :idx_tk_history_references_import
      t.check_constraint "kind IN ('tax_return', 'operation_task')", name: :tk_history_references_kind_check
      t.check_constraint "kind <> 'operation_task' OR client_source_id IS NOT NULL", name: :tk_history_references_task_client_check
      t.check_constraint "source_ref_id > 0 AND source_entry_id > 0 AND (client_source_id IS NULL OR client_source_id > 0)",
        name: :tk_history_references_ids_check
    end
    add_import_foreign_key :timekeeping_history_practice_references
  end

  def create_reconciliation_items
    create_table :timekeeping_history_reconciliation_items do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :source_instance, null: false, default: "cornerstone_tax"
      t.string :kind, null: false
      t.string :subject_key, null: false
      t.bigint :source_entry_id
      t.bigint :first_import_id, null: false
      t.bigint :last_import_id, null: false
      t.jsonb :detail, null: false, default: {}
      # open: needs a decision. cleared: the problem went away on a later import.
      # resolved: an authorized person recorded a disposition and reason.
      t.string :status, null: false, default: "open"
      t.string :disposition
      t.text :disposition_reason
      t.references :disposed_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :disposed_at
      t.timestamps

      t.index %i[company_id source_instance kind subject_key], unique: true, name: :idx_tk_history_items_subject
      t.index %i[company_id status], name: :idx_tk_history_items_status
      t.index %i[company_id source_entry_id], name: :idx_tk_history_items_entry
      t.check_constraint "status IN ('open', 'cleared', 'resolved')", name: :tk_history_items_status_check
      t.check_constraint "char_length(subject_key) BETWEEN 1 AND 200", name: :tk_history_items_subject_check
      t.check_constraint "source_entry_id IS NULL OR source_entry_id > 0", name: :tk_history_items_entry_check
      t.check_constraint "(status = 'resolved') = (disposition IS NOT NULL) AND " \
                         "(disposition IS NULL) = (disposed_by_user_id IS NULL) AND (disposition IS NULL) = (disposed_at IS NULL) AND " \
                         "(disposition IS NULL OR char_length(btrim(disposition_reason)) BETWEEN 1 AND 500)",
        name: :tk_history_items_disposition_check
    end
    %i[first_import_id last_import_id].each do |column|
      add_foreign_key :timekeeping_history_reconciliation_items, :timekeeping_history_imports,
        column: [ column, :company_id ], primary_key: %i[id company_id],
        name: "fk_tk_history_items_#{column.to_s.delete_suffix('_id')}", on_delete: :restrict
    end
  end

  def add_import_foreign_key(table)
    add_foreign_key table, :timekeeping_history_imports,
      column: %i[import_id company_id], primary_key: %i[id company_id],
      name: "fk_#{table.to_s.sub('timekeeping_history_', 'tk_history_')}_import", on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
