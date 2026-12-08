# frozen_string_literal: true

require_relative "support/external_workforce_conversion_guards"

# Conversion of stored external workforce history into native Payroll time,
# schedules and leave (p3.13, #886). A run is one snapshot's conversion (it
# resumes on retry); an item is one source record's outcome in that run:
# converted (with its native target), skipped because an earlier snapshot
# already converted it, unmatched (with the reason and who resolves it) or
# failed. A link ties two items together (a leave request to the schedules that
# cover its dates, a break to its time entry). The p3.12 snapshot rows are
# never changed; every item keeps the source checksum it converted.
class CreateExternalWorkforceConversion < ActiveRecord::Migration[8.1]
  RUNS = :external_workforce_conversion_runs
  ITEMS = :external_workforce_conversion_items
  LINKS = :external_workforce_conversion_links
  TABLES = [ RUNS, ITEMS, LINKS ].freeze
  DISPOSITIONS = %w[converted skipped_existing unmatched failed].freeze
  OWNERS = %w[operator worker_mapping source_data engineering].freeze
  LINK_TYPES = %w[time_entry_category time_entry_break time_entry_revision time_entry_batch_item review_batch_item
                  leave_schedule_cover time_entry_schedule worker_category worker_review_group reviewer_candidate].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table RUNS do |t|
      t.bigint :company_id, null: false
      t.string :source_system, null: false
      t.bigint :snapshot_id, null: false
      t.string :status, null: false, default: "in_progress"
      t.integer :attempt_count, null: false, default: 1
      t.bigint :started_by_user_id, null: false
      t.bigint :last_attempt_by_user_id, null: false
      t.datetime :started_at, null: false
      t.datetime :last_attempt_at, null: false
      t.datetime :completed_at
      t.string :failure_code
      t.text :failure_detail
      t.jsonb :summary, null: false, default: {}
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index %i[company_id source_system snapshot_id], unique: true, name: :idx_ext_conversion_runs_snapshot
      t.index %i[id company_id], unique: true, name: :idx_ext_conversion_runs_tenant_key
      t.index %i[company_id status], name: :idx_ext_conversion_runs_status
      t.index :started_by_user_id, name: :idx_ext_conversion_runs_started_by
      t.index :last_attempt_by_user_id, name: :idx_ext_conversion_runs_last_actor

      t.check_constraint "source_system IN ('aire')", name: :ext_conversion_runs_source_check
      t.check_constraint "status IN ('in_progress', 'completed', 'completed_with_exceptions', 'failed', 'superseded')",
        name: :ext_conversion_runs_status_check
      t.check_constraint "attempt_count >= 1", name: :ext_conversion_runs_attempt_check
      t.check_constraint "jsonb_typeof(summary) = 'object'", name: :ext_conversion_runs_summary_check
      t.check_constraint "status NOT IN ('completed', 'completed_with_exceptions') OR completed_at IS NOT NULL",
        name: :ext_conversion_runs_completed_check
    end

    create_table ITEMS do |t|
      t.bigint :company_id, null: false
      t.string :source_system, null: false
      t.bigint :run_id, null: false
      t.bigint :snapshot_id, null: false
      t.bigint :source_record_id, null: false
      t.string :record_type, null: false
      t.string :source_id, null: false
      t.string :payload_sha256, null: false
      t.string :disposition, null: false
      t.string :reason_code
      t.text :reason
      t.string :owner
      t.string :target_type
      t.bigint :target_id
      t.jsonb :facts, null: false, default: {}
      t.integer :attempt_count, null: false, default: 1
      t.datetime :last_attempt_at, null: false
      t.datetime :converted_at
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index %i[company_id run_id record_type source_id], unique: true, name: :idx_ext_conversion_items_run_source
      t.index %i[id company_id], unique: true, name: :idx_ext_conversion_items_tenant_key
      # One native outcome per source record, ever: a record converted in one
      # snapshot is never converted again by another.
      t.index %i[company_id source_system record_type source_id], unique: true, where: "disposition = 'converted'",
        name: :idx_ext_conversion_items_one_conversion
      t.index %i[company_id target_type target_id], name: :idx_ext_conversion_items_target
      t.index %i[company_id run_id disposition record_type], name: :idx_ext_conversion_items_disposition
      t.index %i[company_id source_system record_type source_id], name: :idx_ext_conversion_items_source_lookup
      t.index %i[source_record_id company_id], name: :idx_ext_conversion_items_record
      t.index %i[snapshot_id company_id source_system], name: :idx_ext_conversion_items_snapshot

      t.check_constraint "source_system IN ('aire')", name: :ext_conversion_items_source_check
      t.check_constraint "record_type ~ '^[a-z][a-z0-9_]{1,63}$'", name: :ext_conversion_items_type_check
      t.check_constraint "source_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'", name: :ext_conversion_items_source_id_check
      t.check_constraint "payload_sha256 ~ '^[0-9a-f]{64}$'", name: :ext_conversion_items_sha_check
      t.check_constraint "disposition IN ('converted', 'skipped_existing', 'unmatched', 'failed')",
        name: :ext_conversion_items_disposition_check
      t.check_constraint "(disposition IN ('converted', 'skipped_existing')) = (target_type IS NOT NULL AND target_id IS NOT NULL)",
        name: :ext_conversion_items_target_check
      t.check_constraint "target_type IS NULL OR target_type ~ '^[A-Z][A-Za-z0-9]{1,63}$'", name: :ext_conversion_items_target_type_check
      t.check_constraint "disposition NOT IN ('unmatched', 'failed') OR (reason_code ~ '^[a-z][a-z0-9_]{1,63}$' AND " \
        "length(btrim(coalesce(reason, ''))) >= 3 AND owner IS NOT NULL)", name: :ext_conversion_items_reason_check
      t.check_constraint "owner IS NULL OR owner IN ('operator', 'worker_mapping', 'source_data', 'engineering')",
        name: :ext_conversion_items_owner_check
      t.check_constraint "(disposition = 'converted') = (converted_at IS NOT NULL)", name: :ext_conversion_items_converted_at_check
      t.check_constraint "jsonb_typeof(facts) = 'object'", name: :ext_conversion_items_facts_check
      t.check_constraint "attempt_count >= 1", name: :ext_conversion_items_attempt_check
    end

    create_table LINKS do |t|
      t.bigint :company_id, null: false
      t.string :source_system, null: false
      t.bigint :run_id, null: false
      t.string :link_type, null: false
      t.bigint :from_item_id, null: false
      t.bigint :to_item_id, null: false
      t.jsonb :details, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[company_id link_type from_item_id to_item_id], unique: true, name: :idx_ext_conversion_links_unique
      t.index %i[company_id to_item_id link_type], name: :idx_ext_conversion_links_target
      t.index %i[run_id company_id], name: :idx_ext_conversion_links_run
      t.index %i[from_item_id company_id], name: :idx_ext_conversion_links_from

      t.check_constraint "source_system IN ('aire')", name: :ext_conversion_links_source_check
      t.check_constraint "link_type IN (#{LINK_TYPES.map { |type| "'#{type}'" }.join(', ')})", name: :ext_conversion_links_type_check
      t.check_constraint "from_item_id <> to_item_id", name: :ext_conversion_links_distinct_check
      t.check_constraint "jsonb_typeof(details) = 'object'", name: :ext_conversion_links_details_check
    end

    add_foreign_key RUNS, :companies, on_delete: :restrict
    add_foreign_key RUNS, :external_workforce_snapshots,
      column: %i[snapshot_id company_id source_system], primary_key: %i[id company_id source_system],
      name: :fk_ext_conversion_runs_snapshot, on_delete: :restrict
    add_foreign_key RUNS, :users, column: :started_by_user_id, on_delete: :restrict
    add_foreign_key RUNS, :users, column: :last_attempt_by_user_id, on_delete: :restrict

    add_foreign_key ITEMS, :companies, on_delete: :restrict
    add_foreign_key ITEMS, RUNS, column: %i[run_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_conversion_items_run, on_delete: :restrict
    add_foreign_key ITEMS, :external_workforce_snapshots,
      column: %i[snapshot_id company_id source_system], primary_key: %i[id company_id source_system],
      name: :fk_ext_conversion_items_snapshot, on_delete: :restrict
    add_foreign_key ITEMS, :external_workforce_snapshot_records, column: %i[source_record_id company_id],
      primary_key: %i[id company_id], name: :fk_ext_conversion_items_record, on_delete: :restrict

    add_foreign_key LINKS, :companies, on_delete: :restrict
    add_foreign_key LINKS, RUNS, column: %i[run_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_conversion_links_run, on_delete: :restrict
    add_foreign_key LINKS, ITEMS, column: %i[from_item_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_conversion_links_from, on_delete: :restrict
    add_foreign_key LINKS, ITEMS, column: %i[to_item_id company_id], primary_key: %i[id company_id],
      name: :fk_ext_conversion_links_to, on_delete: :restrict

    execute ExternalWorkforceConversionGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    ExternalWorkforceConversionGuards.refuse_retained_provenance!(connection)

    # Dropping a table drops its triggers, check constraints, foreign keys and
    # RLS policies with it.
    drop_table LINKS
    drop_table ITEMS
    drop_table RUNS
    ExternalWorkforceConversionGuards::FUNCTIONS.each { |name| execute "DROP FUNCTION IF EXISTS #{name}()" }
  end

  private

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
