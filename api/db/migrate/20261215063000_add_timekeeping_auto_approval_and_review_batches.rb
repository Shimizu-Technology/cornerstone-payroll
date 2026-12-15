# frozen_string_literal: true

require_relative "support/timekeeping_review_batch_guards"

# p3.09 (#882): ordinary-shift auto-approval configuration on company clock
# rules, first-class reversible review batches, and append-only decision
# provenance for auto-approvals, bulk review batches, and batch undos.
#
# A batch undo records a `pending` decision, so the reason check that
# 20261211000000 relaxed for approvals now also requires a reason for
# `pending`. One new RLS table (timekeeping_review_batches).
class AddTimekeepingAutoApprovalAndReviewBatches < ActiveRecord::Migration[8.1]
  TABLES = TimekeepingReviewBatchGuards::TABLES
  REASON_CHECK = :tk_shift_review_decisions_reason_check

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    extend_clock_rules
    create_review_batches
    extend_shift_review_decisions
    execute TimekeepingReviewBatchGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE timekeeping_review_batches, timekeeping_shift_review_decisions, timekeeping_clock_rules IN ACCESS EXCLUSIVE MODE"

    if connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_review_batches)") ||
        connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_shift_review_decisions WHERE decision_source <> 'manual' OR actor_user_id IS NULL OR review_status = 'pending' OR review_batch_id IS NOT NULL)") ||
        connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_clock_rules WHERE auto_approve_ordinary_shifts OR auto_approve_max_minutes IS NOT NULL)")
      raise ActiveRecord::IrreversibleMigration,
        "Ordinary-shift auto-approval and review batch history must be retained. Switch off Phone clock and roll back the application code."
    end

    remove_check_constraint :timekeeping_shift_review_decisions, name: :tk_shift_review_decisions_auto_approval_status_check
    remove_check_constraint :timekeeping_shift_review_decisions, name: :tk_shift_review_decisions_pending_source_check
    remove_check_constraint :timekeeping_shift_review_decisions, name: :tk_shift_review_decisions_batch_source_check
    remove_check_constraint :timekeeping_shift_review_decisions, name: :tk_shift_review_decisions_actor_source_check
    remove_check_constraint :timekeeping_shift_review_decisions, name: :tk_shift_review_decisions_source_check
    remove_check_constraint :timekeeping_shift_review_decisions, name: :tk_shift_review_decisions_review_status_check
    add_check_constraint :timekeeping_shift_review_decisions,
      "review_status IN ('approved', 'denied', 'needs_correction')",
      name: :tk_shift_review_decisions_review_status_check
    remove_check_constraint :timekeeping_shift_review_decisions, name: REASON_CHECK
    add_check_constraint :timekeeping_shift_review_decisions, reason_check_sql(%w[denied needs_correction]), name: REASON_CHECK

    remove_foreign_key :timekeeping_shift_review_decisions, name: :fk_tk_shift_review_decisions_batch
    remove_index :timekeeping_shift_review_decisions, name: :idx_tk_shift_review_decisions_company_batch
    remove_column :timekeeping_shift_review_decisions, :review_batch_id
    remove_column :timekeeping_shift_review_decisions, :decision_source
    change_column_null :timekeeping_shift_review_decisions, :actor_user_id, false

    drop_table :timekeeping_review_batches
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_review_batches()"

    remove_check_constraint :timekeeping_clock_rules, name: :tk_clock_rules_auto_approve_enabled_requires_max_check
    remove_check_constraint :timekeeping_clock_rules, name: :tk_clock_rules_auto_approve_max_minutes_check
    remove_column :timekeeping_clock_rules, :auto_approve_max_minutes
    remove_column :timekeeping_clock_rules, :auto_approve_ordinary_shifts
  end

  private

  def reason_check_sql(reason_required_statuses)
    <<~SQL.squish
      (
        review_status = 'approved'
        AND overtime_authorization_status <> 'denied_unauthorized'
        AND (reason IS NULL OR (char_length(btrim(reason)) >= 1 AND char_length(btrim(reason)) <= 1000))
      ) OR (
        (review_status IN (#{reason_required_statuses.map { |status| "'#{status}'" }.join(', ')})
          OR overtime_authorization_status = 'denied_unauthorized')
        AND reason IS NOT NULL
        AND char_length(btrim(reason)) >= 1
        AND char_length(btrim(reason)) <= 1000
      )
    SQL
  end

  def extend_clock_rules
    add_column :timekeeping_clock_rules, :auto_approve_ordinary_shifts, :boolean, null: false, default: false
    add_column :timekeeping_clock_rules, :auto_approve_max_minutes, :integer

    add_check_constraint :timekeeping_clock_rules,
      "auto_approve_max_minutes IS NULL OR auto_approve_max_minutes BETWEEN 1 AND 1440",
      name: :tk_clock_rules_auto_approve_max_minutes_check
    add_check_constraint :timekeeping_clock_rules,
      "NOT auto_approve_ordinary_shifts OR auto_approve_max_minutes IS NOT NULL",
      name: :tk_clock_rules_auto_approve_enabled_requires_max_check
  end

  def create_review_batches
    create_table :timekeeping_review_batches do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :module_switch_id, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: { name: :idx_tk_review_batches_actor }
      t.string :actor_role, null: false
      t.string :review_status, null: false
      t.string :reason, null: false
      t.string :action_key, null: false
      t.string :request_fingerprint, null: false
      t.string :status, null: false, default: "active"
      t.integer :requested_count, null: false, default: 0
      t.integer :saved_count, null: false, default: 0
      t.integer :refused_count, null: false, default: 0
      t.bigint :review_group_ids, array: true, null: false, default: []
      t.jsonb :results_snapshot, null: false, default: []
      t.datetime :finalized_at
      t.datetime :undone_at
      t.references :undone_by_user, foreign_key: { to_table: :users, on_delete: :restrict }, index: { name: :idx_tk_review_batches_undone_by }
      t.string :undo_reason
      t.string :undo_action_key
      t.string :undo_request_fingerprint
      t.integer :reverted_count, null: false, default: 0
      t.integer :preserved_count, null: false, default: 0
      t.jsonb :undo_results_snapshot, null: false, default: []
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_review_batches_tenant_key
      t.index %i[company_id action_key], unique: true, name: :idx_tk_review_batches_company_action_key
      t.index %i[company_id undo_action_key],
        unique: true,
        where: "undo_action_key IS NOT NULL",
        name: :idx_tk_review_batches_company_undo_action_key
      t.index %i[company_id created_at],
        order: { created_at: :desc },
        name: :idx_tk_review_batches_company_created

      t.check_constraint "review_status IN ('approved', 'needs_correction')",
        name: :tk_review_batches_review_status_check
      t.check_constraint "status IN ('active', 'undone')",
        name: :tk_review_batches_status_check
      t.check_constraint "char_length(btrim(actor_role)) BETWEEN 1 AND 64",
        name: :tk_review_batches_actor_role_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 1000",
        name: :tk_review_batches_reason_check
      t.check_constraint "char_length(btrim(action_key)) BETWEEN 1 AND 128",
        name: :tk_review_batches_action_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'",
        name: :tk_review_batches_fingerprint_check
      t.check_constraint "requested_count >= 0 AND saved_count >= 0 AND refused_count >= 0 AND reverted_count >= 0 AND preserved_count >= 0",
        name: :tk_review_batches_counts_check
      t.check_constraint(
        "(status = 'active' AND undone_at IS NULL AND undone_by_user_id IS NULL AND undo_reason IS NULL " \
        "AND undo_action_key IS NULL AND undo_request_fingerprint IS NULL) " \
        "OR (status = 'undone' AND finalized_at IS NOT NULL AND undone_at IS NOT NULL AND undone_by_user_id IS NOT NULL " \
        "AND char_length(btrim(undo_reason)) BETWEEN 1 AND 1000 AND char_length(btrim(undo_action_key)) BETWEEN 1 AND 128 " \
        "AND undo_request_fingerprint ~ '^[0-9a-f]{64}$')",
        name: :tk_review_batches_lifecycle_check
      )
    end

    add_foreign_key :timekeeping_review_batches, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_review_batches_module_switch, on_delete: :restrict
  end

  def extend_shift_review_decisions
    change_column_null :timekeeping_shift_review_decisions, :actor_user_id, true
    add_column :timekeeping_shift_review_decisions, :decision_source, :string, null: false, default: "manual"
    add_column :timekeeping_shift_review_decisions, :review_batch_id, :bigint

    add_index :timekeeping_shift_review_decisions, %i[company_id review_batch_id],
      where: "review_batch_id IS NOT NULL",
      name: :idx_tk_shift_review_decisions_company_batch
    add_foreign_key :timekeeping_shift_review_decisions, :timekeeping_review_batches,
      column: %i[review_batch_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_shift_review_decisions_batch, on_delete: :restrict, validate: false

    remove_check_constraint :timekeeping_shift_review_decisions, name: :tk_shift_review_decisions_review_status_check
    remove_check_constraint :timekeeping_shift_review_decisions, name: REASON_CHECK
    add_decision_check :tk_shift_review_decisions_review_status_check,
      "review_status IN ('approved', 'denied', 'needs_correction', 'pending')"
    add_decision_check REASON_CHECK, reason_check_sql(%w[denied needs_correction pending])
    add_decision_check :tk_shift_review_decisions_source_check,
      "decision_source IN ('manual', 'bulk_batch', 'batch_undo', 'auto_approval')"
    add_decision_check :tk_shift_review_decisions_actor_source_check,
      "(decision_source = 'auto_approval' AND actor_user_id IS NULL) OR (decision_source <> 'auto_approval' AND actor_user_id IS NOT NULL)"
    add_decision_check :tk_shift_review_decisions_batch_source_check,
      "(decision_source IN ('bulk_batch', 'batch_undo') AND review_batch_id IS NOT NULL) OR (decision_source IN ('manual', 'auto_approval') AND review_batch_id IS NULL)"
    add_decision_check :tk_shift_review_decisions_pending_source_check,
      "review_status <> 'pending' OR decision_source = 'batch_undo'"
    add_decision_check :tk_shift_review_decisions_auto_approval_status_check,
      "decision_source <> 'auto_approval' OR review_status = 'approved'"

    validate_foreign_key :timekeeping_shift_review_decisions, name: :fk_tk_shift_review_decisions_batch
  end

  # Added NOT VALID, then validated, so the scan of existing decisions does not
  # hold the table lock.
  def add_decision_check(name, expression)
    add_check_constraint :timekeeping_shift_review_decisions, expression, name: name, validate: false
    validate_check_constraint :timekeeping_shift_review_decisions, name: name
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
