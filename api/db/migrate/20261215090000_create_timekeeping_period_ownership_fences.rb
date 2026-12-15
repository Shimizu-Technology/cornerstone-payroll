# frozen_string_literal: true

require_relative "support/timekeeping_period_ownership_fence_guards"

# Two-sided dated period ownership fence (p3.16, #889). Additive only: two
# company-scoped tables under the standard company RLS policy. A company with
# no fence row is untouched. See TimekeepingPeriodOwnershipFenceGuards for the
# state machine the database enforces.
#
# - timekeeping_period_ownership_fences: one row per company. native_effective_on
#   is the Guam date from which native Payroll owns pay periods. state and
#   activation_generation record the two-phase handshake with the external
#   time source; the external_* and native_* columns keep the proof that each
#   writer was fenced and its in-flight writes were accounted for.
# - timekeeping_period_ownership_fence_events: append-only history of every
#   transition, refusal and stale retry, with the actor and the proof.
#
# Zero-downtime: the two tables, their guards and RLS policies are created in
# one brief transaction under a 5s lock_timeout. Foreign keys to existing
# tables (companies, users, time_tracking_sources) are added NOT VALID there
# and each validated in its own transaction (SHARE ROW EXCLUSIVE on the new
# table, ROW SHARE on the referenced one, so writers keep working). Every step
# is skipped when a rerun after an interruption finds it already done. No
# index is added to an existing table.
class CreateTimekeepingPeriodOwnershipFences < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  FENCE_TABLE = :timekeeping_period_ownership_fences
  EVENT_TABLE = :timekeeping_period_ownership_fence_events
  STATES = %w[legacy_only activating_native native_active rolling_back_to_legacy].freeze
  EVENT_TYPES = %w[
    activation_begun activation_completed activation_refused
    rollback_begun rollback_completed rollback_refused stale_generation_rejected
  ].freeze

  # [table, foreign key name] pairs added NOT VALID and validated apart.
  EXISTING_TABLE_FOREIGN_KEYS = [
    [ FENCE_TABLE, :fk_tk_pof_company ],
    [ FENCE_TABLE, :fk_tk_pof_source ],
    [ FENCE_TABLE, :fk_tk_pof_updated_by ],
    [ EVENT_TABLE, :fk_tk_pofe_company ],
    [ EVENT_TABLE, :fk_tk_pofe_actor ]
  ].freeze

  def up
    locked_step { create_tables unless table_exists?(FENCE_TABLE) && table_exists?(EVENT_TABLE) }
    EXISTING_TABLE_FOREIGN_KEYS.each do |table, name|
      locked_step { validate_foreign_key table, name: name unless foreign_key_validated?(table, name) }
    end
  end

  def down
    locked_step do
      # Retained fence rows and events are evidence of which writer owned which
      # period. FORCE RLS would otherwise hide them from the maintenance owner.
      TimekeepingPeriodOwnershipFenceGuards.refuse_retained_evidence!(connection)

      # Dropping a table drops its triggers, check constraints, foreign keys and
      # RLS policies with it. Events first: they reference the fence.
      drop_table EVENT_TABLE if table_exists?(EVENT_TABLE)
      drop_table FENCE_TABLE if table_exists?(FENCE_TABLE)
      execute "DROP FUNCTION IF EXISTS protect_timekeeping_period_ownership_fence_events()"
      execute "DROP FUNCTION IF EXISTS protect_timekeeping_period_ownership_fences()"
    end
  end

  private

  def locked_step
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      yield
    end
  end

  def foreign_key_validated?(table, name)
    connection.select_value(<<~SQL)
      SELECT convalidated FROM pg_constraint
      WHERE conrelid = #{connection.quote(table.to_s)}::regclass AND conname = #{connection.quote(name.to_s)}
    SQL
  end

  def create_tables
    create_table FENCE_TABLE do |t|
      t.bigint :company_id, null: false
      t.date :native_effective_on, null: false
      t.string :state, null: false, default: "legacy_only"
      t.integer :activation_generation, null: false, default: 0
      t.bigint :time_tracking_source_id
      t.string :external_source_key
      t.string :fence_nonce
      t.datetime :external_fenced_at
      t.string :external_fence_checksum
      t.datetime :external_in_flight_accounted_at
      t.datetime :native_fenced_at
      t.datetime :native_in_flight_accounted_at
      t.datetime :activated_at
      t.datetime :rolled_back_at
      t.bigint :updated_by_user_id, null: false
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.index :company_id, unique: true, name: :idx_tk_pof_company
      t.index %i[id company_id], unique: true, name: :idx_tk_pof_tenant_key
      t.index %i[time_tracking_source_id company_id], where: "time_tracking_source_id IS NOT NULL", name: :idx_tk_pof_source
      t.index :updated_by_user_id, name: :idx_tk_pof_updated_by

      t.check_constraint "state IN (#{STATES.map { |s| "'#{s}'" }.join(', ')})", name: :tk_pof_state_check
      t.check_constraint "activation_generation >= 0", name: :tk_pof_generation_check
      t.check_constraint "state IS NOT NULL AND ((state = 'legacy_only') OR (activation_generation IS NOT NULL AND activation_generation >= 1))",
        name: :tk_pof_generation_started_check
      t.check_constraint "external_source_key IS NULL OR external_source_key ~ '^[a-z][a-z0-9_]{0,63}$'",
        name: :tk_pof_source_key_check
      t.check_constraint "external_fence_checksum IS NULL OR external_fence_checksum ~ '^[0-9a-f]{64}$'",
        name: :tk_pof_checksum_check
      t.check_constraint "fence_nonce IS NULL OR fence_nonce ~ '^[0-9a-f]{32,64}$'", name: :tk_pof_nonce_check
      # native_active is reachable only with the verified external fence, the
      # accounted in-flight writes on both sides, and the activation time.
      t.check_constraint <<~SQL.squish, name: :tk_pof_native_active_proof_check
        state IS NOT NULL AND state <> 'native_active' OR (
          external_fenced_at IS NOT NULL AND external_fence_checksum IS NOT NULL
          AND external_in_flight_accounted_at IS NOT NULL
          AND native_in_flight_accounted_at IS NOT NULL AND activated_at IS NOT NULL
        )
      SQL
      t.check_constraint "(external_source_key IS NULL) OR (time_tracking_source_id IS NOT NULL)",
        name: :tk_pof_source_pair_check
    end
    add_foreign_key FENCE_TABLE, :companies, name: :fk_tk_pof_company, on_delete: :restrict, validate: false
    add_foreign_key FENCE_TABLE, :time_tracking_sources,
      column: %i[time_tracking_source_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_pof_source, on_delete: :restrict, validate: false
    add_foreign_key FENCE_TABLE, :users, column: :updated_by_user_id,
      name: :fk_tk_pof_updated_by, on_delete: :restrict, validate: false

    create_table EVENT_TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :fence_id, null: false
      t.bigint :actor_user_id, null: false
      t.string :event_type, null: false
      t.string :outcome, null: false
      t.string :refusal_code
      t.string :from_state, null: false
      t.string :to_state, null: false
      t.integer :activation_generation, null: false
      t.date :native_effective_on, null: false
      t.string :request_id, null: false
      t.string :proof_checksum
      t.jsonb :external_proof, null: false, default: {}
      t.jsonb :native_inventory, null: false, default: {}
      t.text :reason, null: false
      t.datetime :created_at, null: false

      t.index %i[company_id request_id], unique: true, name: :idx_tk_pofe_request
      t.index %i[fence_id created_at], name: :idx_tk_pofe_fence_time
      t.index :actor_user_id, name: :idx_tk_pofe_actor

      t.check_constraint "event_type IN (#{EVENT_TYPES.map { |s| "'#{s}'" }.join(', ')})", name: :tk_pofe_type_check
      t.check_constraint "outcome IN ('applied', 'refused')", name: :tk_pofe_outcome_check
      t.check_constraint "(outcome = 'refused') = (refusal_code IS NOT NULL)", name: :tk_pofe_refusal_check
      t.check_constraint "from_state IN (#{STATES.map { |s| "'#{s}'" }.join(', ')})", name: :tk_pofe_from_check
      t.check_constraint "to_state IN (#{STATES.map { |s| "'#{s}'" }.join(', ')})", name: :tk_pofe_to_check
      t.check_constraint "activation_generation >= 0", name: :tk_pofe_generation_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 500", name: :tk_pofe_reason_check
      t.check_constraint "request_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'",
        name: :tk_pofe_request_check
      t.check_constraint "proof_checksum IS NULL OR proof_checksum ~ '^[0-9a-f]{64}$'", name: :tk_pofe_checksum_check
    end
    add_foreign_key EVENT_TABLE, :companies, name: :fk_tk_pofe_company, on_delete: :restrict, validate: false
    # Both sides are new and empty, so this one is valid from the start.
    add_foreign_key EVENT_TABLE, FENCE_TABLE,
      column: %i[fence_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_pofe_fence, on_delete: :restrict
    add_foreign_key EVENT_TABLE, :users, column: :actor_user_id,
      name: :fk_tk_pofe_actor, on_delete: :restrict, validate: false

    execute TimekeepingPeriodOwnershipFenceGuards.schema_sql
    install_rls_policies
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    [ FENCE_TABLE, EVENT_TABLE ].each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
