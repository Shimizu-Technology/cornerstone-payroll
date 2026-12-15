# frozen_string_literal: true

require_relative "support/timekeeping_handoff_rehearsal_guards"

# Scheduled clock handoff rehearsal and readiness gate tables (p3.17, #890).
# Additive only: two company-scoped tables under the standard company RLS
# policy, with composite tenant foreign keys, demo-only insert enforcement,
# append-only immutability triggers, and retained-evidence rollback protection.
class CreateTimekeepingHandoffRehearsals < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  REHEARSAL_TABLE = :timekeeping_handoff_rehearsals
  ITEM_TABLE = :timekeeping_handoff_rehearsal_items
  MODES = %w[readiness_check rehearsal_dry_run rehearsal_e2e].freeze
  OUTCOMES = %w[blocked cleared].freeze
  CHECK_CODES = %w[
    unexplained_difference undelivered_payment delayed_receipt
    precreated_draft published_calendar legacy_item_routed_forward
  ].freeze
  ITEM_STATUSES = %w[blocking cleared accounted pinned fenced verified].freeze
  PAYING_PATHS = %w[
    none legacy_settlement native_next_regular
    native_corrective_paycheck not_payable conflict_multiple_paths
  ].freeze
  SHA256_PATTERN = "'^[0-9a-f]{64}$'"
  UUID_PATTERN = "'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'"

  def up
    # All indexes and checks belong to new, empty tables. Release the locks
    # on referenced tables before validating each foreign key separately.
    with_lock_timeout do
      create_rehearsal_tables
    end

    [ REHEARSAL_TABLE, ITEM_TABLE ].each do |table|
      connection.foreign_keys(table).each do |key|
        with_lock_timeout { validate_foreign_key table, name: key.name }
      end
    end
  end

  def down
    with_lock_timeout do
      drop_rehearsal_tables
    end
  end

  private

  def with_lock_timeout
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      yield
    end
  end

  def create_rehearsal_tables
    create_table REHEARSAL_TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :fence_id
      t.bigint :actor_user_id, null: false
      t.string :request_id, null: false
      t.string :mode, null: false, default: "readiness_check"
      t.boolean :rehearsal_only, null: false, default: true
      t.boolean :disburses_money, null: false, default: false
      t.date :native_effective_on, null: false
      t.integer :fence_generation, null: false, default: 0
      t.string :outcome, null: false
      t.integer :blocking_count, null: false, default: 0
      t.jsonb :blocking_codes, null: false, default: []
      t.string :inventory_checksum, null: false
      t.string :clearance_digest
      t.jsonb :check_results, null: false, default: {}
      t.jsonb :summary, null: false, default: {}
      t.text :reason, null: false
      t.datetime :created_at, null: false

      t.index %i[id company_id], unique: true, name: :idx_tk_hr_tenant_key
      t.index %i[company_id request_id], unique: true, name: :idx_tk_hr_company_request
      t.index %i[company_id native_effective_on created_at], name: :idx_tk_hr_company_effective
      t.index %i[company_id clearance_digest], where: "clearance_digest IS NOT NULL", name: :idx_tk_hr_clearance
      t.index %i[fence_id company_id], where: "fence_id IS NOT NULL", name: :idx_tk_hr_fence
      t.index :actor_user_id, name: :idx_tk_hr_actor

      t.check_constraint "mode IN (#{MODES.map { |s| "'#{s}'" }.join(', ')})", name: :tk_hr_mode_check
      t.check_constraint "disburses_money = false", name: :tk_hr_no_disbursement_check
      t.check_constraint "fence_generation >= 0", name: :tk_hr_generation_check
      t.check_constraint "outcome IN (#{OUTCOMES.map { |s| "'#{s}'" }.join(', ')})", name: :tk_hr_outcome_check
      t.check_constraint "blocking_count >= 0", name: :tk_hr_blocking_count_check
      t.check_constraint "outcome IS NOT NULL AND blocking_count IS NOT NULL AND (outcome = 'blocked') = (blocking_count > 0)", name: :tk_hr_outcome_blocking_check
      t.check_constraint "jsonb_typeof(blocking_codes) = 'array'", name: :tk_hr_blocking_codes_json_check
      t.check_constraint "inventory_checksum ~ #{SHA256_PATTERN}", name: :tk_hr_inventory_checksum_check
      t.check_constraint "outcome IS NOT NULL AND (outcome = 'cleared') = (clearance_digest IS NOT NULL)", name: :tk_hr_clearance_presence_check
      t.check_constraint "clearance_digest IS NULL OR clearance_digest ~ #{SHA256_PATTERN}", name: :tk_hr_clearance_digest_check
      t.check_constraint "jsonb_typeof(check_results) = 'object'", name: :tk_hr_check_results_json_check
      t.check_constraint "jsonb_typeof(summary) = 'object'", name: :tk_hr_summary_json_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 500", name: :tk_hr_reason_check
      t.check_constraint "request_id ~ #{UUID_PATTERN}", name: :tk_hr_request_id_check
    end

    add_foreign_key REHEARSAL_TABLE, :companies, on_delete: :restrict, validate: false
    add_foreign_key REHEARSAL_TABLE, :timekeeping_period_ownership_fences,
      column: %i[fence_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_hr_fence, on_delete: :restrict, validate: false
    add_foreign_key REHEARSAL_TABLE, :users, column: :actor_user_id, on_delete: :restrict, validate: false

    create_table ITEM_TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :rehearsal_id, null: false
      t.string :check_code, null: false
      t.string :item_key, null: false
      t.string :source_record_type, null: false
      t.string :source_record_id, null: false
      t.string :status, null: false
      t.boolean :blocking, null: false, default: false
      t.string :blocking_code
      t.string :disposition, null: false
      t.bigint :owner_user_id
      t.string :owner_label
      t.date :deadline_on
      t.string :paying_path, null: false, default: "none"
      t.integer :paying_path_count, null: false, default: 0
      t.string :evidence_checksum
      t.jsonb :details, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[rehearsal_id check_code item_key], unique: true, name: :idx_tk_hri_rehearsal_key
      t.index %i[company_id rehearsal_id], name: :idx_tk_hri_company_rehearsal
      t.index %i[company_id check_code blocking], name: :idx_tk_hri_company_check_blocking
      t.index :owner_user_id, where: "owner_user_id IS NOT NULL", name: :idx_tk_hri_owner

      t.check_constraint "check_code IN (#{CHECK_CODES.map { |s| "'#{s}'" }.join(', ')})", name: :tk_hri_check_code_check
      t.check_constraint "char_length(btrim(item_key)) BETWEEN 1 AND 200", name: :tk_hri_item_key_check
      t.check_constraint "char_length(btrim(source_record_type)) BETWEEN 1 AND 120", name: :tk_hri_source_type_check
      t.check_constraint "char_length(btrim(source_record_id)) BETWEEN 1 AND 160", name: :tk_hri_source_id_check
      t.check_constraint "status IN (#{ITEM_STATUSES.map { |s| "'#{s}'" }.join(', ')})", name: :tk_hri_status_check
      t.check_constraint "status IS NOT NULL AND blocking IS NOT NULL AND (status = 'blocking') = blocking", name: :tk_hri_blocking_status_check
      t.check_constraint "blocking IS NOT NULL AND blocking = (blocking_code IS NOT NULL)", name: :tk_hri_blocking_code_check
      t.check_constraint "char_length(btrim(disposition)) BETWEEN 1 AND 200", name: :tk_hri_disposition_check
      t.check_constraint "paying_path IN (#{PAYING_PATHS.map { |s| "'#{s}'" }.join(', ')})", name: :tk_hri_paying_path_check
      t.check_constraint "paying_path_count >= 0", name: :tk_hri_paying_path_count_check
      t.check_constraint "evidence_checksum IS NULL OR evidence_checksum ~ #{SHA256_PATTERN}", name: :tk_hri_checksum_check
      t.check_constraint "jsonb_typeof(details) = 'object'", name: :tk_hri_details_json_check
    end

    add_foreign_key ITEM_TABLE, :companies, on_delete: :restrict, validate: false
    add_foreign_key ITEM_TABLE, REHEARSAL_TABLE,
      column: %i[rehearsal_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_hri_rehearsal, on_delete: :restrict, validate: false
    add_foreign_key ITEM_TABLE, :users, column: :owner_user_id, on_delete: :restrict, validate: false

    execute TimekeepingHandoffRehearsalGuards.schema_sql
    install_rls_policies
  end

  def drop_rehearsal_tables
    # Retained rehearsal and clearance records are release-gate evidence.
    # app.rls_mode = 'system' evaluates the RLS policy across all tenants even
    # under FORCE RLS and NOBYPASSRLS roles (where row_security = off errors).
    execute "SET LOCAL app.rls_mode = 'system'"
    TimekeepingHandoffRehearsalGuards.refuse_retained_evidence!(connection)

    drop_table ITEM_TABLE if table_exists?(ITEM_TABLE)
    drop_table REHEARSAL_TABLE if table_exists?(REHEARSAL_TABLE)
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_handoff_rehearsal_items()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_handoff_rehearsals()"
    execute "DROP FUNCTION IF EXISTS guard_timekeeping_handoff_rehearsal_demo_only()"
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    [ REHEARSAL_TABLE, ITEM_TABLE ].each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
