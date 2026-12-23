# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_return_bulk_run_guards"

# One bulk change to Tax returns (assign, move stage, due date, priority,
# 8879 requested) and how it went, so a queued change never depends on a
# cache entry: the job reads its run from here, records progress and
# per-return results as it goes, and always ends it done or failed.
#
# tax_return_bulk_runs is an isolated Tax RLS table (RLS_TAX_PROTECTED_TABLES,
# never Payroll PROTECTED_TABLES) with ENABLE + FORCE ROW LEVEL SECURITY
# installed here, so only the organization's Tax staff scope and the audited
# Tax system scope read or write it. The person who started a run is tied to
# the organization by a composite foreign key. public_id is a random
# identifier the API shows instead of the row ID; a run is only ever read
# back for the person who started it. organization_id is pinned for life
# (TaxReturnBulkRunGuards, also installed by DatabaseIntegrity).
class CreateTaxReturnBulkRuns < ActiveRecord::Migration[8.1]
  TABLE = TaxReturnBulkRunGuards::TABLE
  ACTIONS = %w[assign_preparer assign_reviewer move_stage set_due_date set_priority request_signature].freeze
  STATUSES = %w[queued running done failed].freeze
  MAX_ROWS = 2_000

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :requested_by_id, null: false
      t.string :public_id, null: false
      t.string :bulk_action, null: false
      t.jsonb :value
      t.string :selection, null: false
      t.bigint :return_ids, array: true, null: false, default: []
      t.integer :expected_total
      t.string :status, null: false, default: "queued"
      t.integer :total, null: false, default: 0
      t.integer :processed, null: false, default: 0
      t.integer :changed_count, null: false, default: 0
      t.integer :unchanged_count, null: false, default: 0
      t.integer :failed_count, null: false, default: 0
      t.jsonb :results, null: false, default: []
      t.string :error_code
      t.timestamptz :started_at
      t.timestamptz :finished_at
      # The worker that claimed the run, and when it last finished a return.
      # Its writes only land while the run is still running under this claim
      # (TaxReturnBulkRun#fenced_update!), so a run closed as stale stays closed.
      t.string :claim_token
      t.timestamptz :heartbeat_at
      t.timestamps null: false

      t.check_constraint "public_id ~ '^[0-9a-f]{32}$'", name: "#{TABLE}_public_id_check"
      t.check_constraint "bulk_action IN (#{quoted(ACTIONS)})", name: "#{TABLE}_bulk_action_check"
      t.check_constraint "selection IN ('ids', 'filter')", name: "#{TABLE}_selection_check"
      t.check_constraint "status IN (#{quoted(STATUSES)})", name: "#{TABLE}_status_check"
      t.check_constraint "cardinality(return_ids) BETWEEN 1 AND #{MAX_ROWS} AND total = cardinality(return_ids)",
        name: "#{TABLE}_return_ids_check"
      t.check_constraint "expected_total IS NULL OR expected_total BETWEEN 1 AND #{MAX_ROWS}", name: "#{TABLE}_expected_total_check"
      t.check_constraint "processed BETWEEN 0 AND total AND changed_count >= 0 AND unchanged_count >= 0 AND failed_count >= 0 " \
        "AND changed_count + unchanged_count + failed_count = processed", name: "#{TABLE}_counts_check"
      t.check_constraint "jsonb_typeof(results) = 'array' AND jsonb_array_length(results) <= #{MAX_ROWS} " \
        "AND octet_length(results::text) <= 1000000", name: "#{TABLE}_results_check"
      t.check_constraint "value IS NULL OR octet_length(value::text) <= 200", name: "#{TABLE}_value_check"
      t.check_constraint "error_code IS NULL OR error_code ~ '^[a-z_]{1,40}$'", name: "#{TABLE}_error_code_check"
      t.check_constraint "(status IN ('done', 'failed')) = (finished_at IS NOT NULL)", name: "#{TABLE}_finished_check"
      t.check_constraint "claim_token IS NULL OR claim_token ~ '^[0-9a-f]{32}$'", name: "#{TABLE}_claim_token_check"
      t.check_constraint "status <> 'running' OR (claim_token IS NOT NULL AND heartbeat_at IS NOT NULL)",
        name: "#{TABLE}_running_claim_check"
    end

    add_index TABLE, :public_id, unique: true, name: "idx_#{TABLE}_public_id"
    add_index TABLE, %i[organization_id requested_by_id created_at], name: "idx_#{TABLE}_org_requester"
    # One unfinished run per person per organization: a second one waits for
    # the first to end (TaxReturnsController#bulk answers 409 bulk_run_active).
    add_index TABLE, %i[organization_id requested_by_id], unique: true, where: "status IN ('queued', 'running')",
      name: "idx_#{TABLE}_one_active_per_requester"
    add_foreign_key TABLE, :users, column: %i[requested_by_id organization_id], primary_key: %i[id organization_id],
      name: "fk_#{TABLE}_requested_by_tenant", on_delete: :restrict

    execute TaxReturnBulkRunGuards.schema_sql(current_schema)
    RlsDatabase.install_tax_policy!(connection, TABLE)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxReturnBulkRunGuards.drop_sql(current_schema)
    drop_table TABLE
  end

  private

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(", ")
  end
end
