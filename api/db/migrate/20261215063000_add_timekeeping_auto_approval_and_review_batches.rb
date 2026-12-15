# frozen_string_literal: true

require_relative "support/timekeeping_review_batch_guards"

# p3.09 (#882): ordinary-shift auto-approval configuration on company clock
# rules, first-class reversible review batches, and append-only decision
# provenance for auto-approvals, bulk review batches, and batch undos.
#
# A batch undo records a `pending` decision, so the reason check that
# 20261211000000 relaxed for approvals now also requires a reason for
# `pending`. One new RLS table (timekeeping_review_batches).
#
# timekeeping_shift_review_decisions already has rows, so nothing here scans
# it under a lock that blocks writes:
#   1. One short transaction (lock_timeout 5s) adds the columns, the new table,
#      its guards and policies, and every new check and foreign key NOT VALID.
#   2. Each validation then runs on its own, taking a lock that lets writes through.
#   3. The partial batch index is built concurrently, outside a transaction.
# Every step can be repeated after an interrupted run.
class AddTimekeepingAutoApprovalAndReviewBatches < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLES = TimekeepingReviewBatchGuards::TABLES
  REASON_CHECK = :tk_shift_review_decisions_reason_check
  LOCK_TIMEOUT = "5s"
  DECISIONS = :timekeeping_shift_review_decisions
  BATCH_INDEX = :idx_tk_shift_review_decisions_company_batch
  BATCH_FK = :fk_tk_shift_review_decisions_batch
  RETAINED_MESSAGE = "Ordinary-shift auto-approval and review batch history must be retained. " \
    "Switch off Phone clock and roll back the application code."

  DECISION_CHECKS = {
    tk_shift_review_decisions_review_status_check: "review_status IN ('approved', 'denied', 'needs_correction', 'pending')",
    tk_shift_review_decisions_source_check: "decision_source IN ('manual', 'bulk_batch', 'batch_undo', 'auto_approval')",
    tk_shift_review_decisions_actor_source_check:
      "(decision_source = 'auto_approval' AND actor_user_id IS NULL) OR (decision_source <> 'auto_approval' AND actor_user_id IS NOT NULL)",
    tk_shift_review_decisions_batch_source_check:
      "(decision_source IN ('bulk_batch', 'batch_undo') AND review_batch_id IS NOT NULL) OR (decision_source IN ('manual', 'auto_approval') AND review_batch_id IS NULL)",
    tk_shift_review_decisions_pending_source_check: "review_status <> 'pending' OR decision_source = 'batch_undo'",
    tk_shift_review_decisions_auto_approval_status_check: "decision_source <> 'auto_approval' OR review_status = 'approved'"
  }.freeze

  CLOCK_RULE_CHECKS = %i[
    tk_clock_rules_auto_approve_max_minutes_check tk_clock_rules_auto_approve_enabled_requires_max_check
  ].freeze

  def up
    unless columns_added?
      in_short_transaction do
        extend_clock_rules
        create_review_batches
        extend_shift_review_decisions
        execute TimekeepingReviewBatchGuards.schema_sql
        install_rls_policies
      end
    end

    validate_new_constraints
    with_session_lock_timeout do
      # An interrupted concurrent build leaves an invalid index; rebuild it.
      remove_index DECISIONS, name: BATCH_INDEX, algorithm: :concurrently, if_exists: true if invalid_index?
      add_index DECISIONS, %i[company_id review_batch_id], where: "review_batch_id IS NOT NULL",
        name: BATCH_INDEX, algorithm: :concurrently, if_not_exists: true
    end
  end

  def down
    # Repeatable after an interrupted run: once the columns are gone only the validations remain.
    if columns_added?
      in_short_transaction(lock: true) { refuse_if_history_retained! }

      with_session_lock_timeout do
        remove_index DECISIONS, name: BATCH_INDEX, algorithm: :concurrently, if_exists: true
      end

      in_short_transaction(lock: true) do
        refuse_if_history_retained!
        remove_decision_checks
        restore_decision_checks
        remove_foreign_key DECISIONS, name: BATCH_FK
        remove_column DECISIONS, :review_batch_id
        remove_column DECISIONS, :decision_source
        change_column_null DECISIONS, :actor_user_id, false

        drop_table :timekeeping_review_batches
        execute "DROP FUNCTION IF EXISTS protect_timekeeping_review_batches()"

        remove_check_constraint :timekeeping_clock_rules, name: :tk_clock_rules_auto_approve_enabled_requires_max_check
        remove_check_constraint :timekeeping_clock_rules, name: :tk_clock_rules_auto_approve_max_minutes_check
        remove_column :timekeeping_clock_rules, :auto_approve_max_minutes
        remove_column :timekeeping_clock_rules, :auto_approve_ordinary_shifts
      end
    end

    # The restored checks were added NOT VALID; validate them off the table lock.
    with_session_lock_timeout do
      validate_constraint DECISIONS, :tk_shift_review_decisions_review_status_check
      validate_constraint DECISIONS, REASON_CHECK
    end
  end

  private

  # DDL runs in its own short transaction so no lock outlives the statements.
  # SET LOCAL needs one, which disable_ddl_transaction! no longer provides.
  def in_short_transaction(lock: false)
    connection.transaction do
      execute "SET LOCAL lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
      if lock
        execute "SET LOCAL row_security = off"
        execute "LOCK TABLE timekeeping_review_batches, #{DECISIONS}, timekeeping_clock_rules IN ACCESS EXCLUSIVE MODE"
      end
      yield
    end
  end

  # CONCURRENTLY and validations run outside a transaction, so SET LOCAL would have no effect.
  def with_session_lock_timeout
    previous = select_value("SHOW lock_timeout")
    execute "SET lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
    yield
  ensure
    execute "SET lock_timeout = #{connection.quote(previous || '0')}"
  end

  def columns_added?
    column_exists?(DECISIONS, :decision_source)
  end

  def invalid_index?
    select_value(<<~SQL).present?
      SELECT 1
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema()
        AND c.relname = #{connection.quote(BATCH_INDEX.to_s)}
        AND NOT i.indisvalid
    SQL
  end

  # Each validation is its own statement, so a failure leaves the rest repeatable.
  def validate_new_constraints
    with_session_lock_timeout do
      validate_constraint DECISIONS, REASON_CHECK
      DECISION_CHECKS.each_key { |name| validate_constraint DECISIONS, name }
      CLOCK_RULE_CHECKS.each { |name| validate_constraint :timekeeping_clock_rules, name }
      validate_foreign_key DECISIONS, name: BATCH_FK
    end
  end

  def validate_constraint(table, name)
    return unless select_value(<<~SQL) == false
      SELECT convalidated FROM pg_constraint
      WHERE conrelid = #{connection.quote(table.to_s)}::regclass AND conname = #{connection.quote(name.to_s)}
    SQL

    validate_check_constraint table, name: name
  end

  def refuse_if_history_retained!
    return unless connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_review_batches)") ||
      connection.select_value("SELECT EXISTS (SELECT 1 FROM #{DECISIONS} WHERE decision_source <> 'manual' OR actor_user_id IS NULL OR review_status = 'pending' OR review_batch_id IS NOT NULL)") ||
      connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_clock_rules WHERE auto_approve_ordinary_shifts OR auto_approve_max_minutes IS NOT NULL)")

    raise ActiveRecord::IrreversibleMigration, RETAINED_MESSAGE
  end

  def remove_decision_checks
    DECISION_CHECKS.each_key { |name| remove_check_constraint DECISIONS, name: name }
    remove_check_constraint DECISIONS, name: REASON_CHECK
  end

  def restore_decision_checks
    add_check_constraint DECISIONS, "review_status IN ('approved', 'denied', 'needs_correction')",
      name: :tk_shift_review_decisions_review_status_check, validate: false
    add_check_constraint DECISIONS, reason_check_sql(%w[denied needs_correction]), name: REASON_CHECK, validate: false
  end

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
      name: :tk_clock_rules_auto_approve_max_minutes_check, validate: false
    add_check_constraint :timekeeping_clock_rules,
      "NOT auto_approve_ordinary_shifts OR auto_approve_max_minutes IS NOT NULL",
      name: :tk_clock_rules_auto_approve_enabled_requires_max_check, validate: false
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
        "AND undo_reason IS NOT NULL AND undo_action_key IS NOT NULL AND undo_request_fingerprint IS NOT NULL " \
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
    change_column_null DECISIONS, :actor_user_id, true
    add_column DECISIONS, :decision_source, :string, null: false, default: "manual"
    add_column DECISIONS, :review_batch_id, :bigint

    add_foreign_key DECISIONS, :timekeeping_review_batches,
      column: %i[review_batch_id company_id], primary_key: %i[id company_id],
      name: BATCH_FK, on_delete: :restrict, validate: false

    # The status and reason checks are replaced by wider ones; the old ones come
    # off and the new ones go on in this same transaction, NOT VALID.
    remove_check_constraint DECISIONS, name: :tk_shift_review_decisions_review_status_check
    remove_check_constraint DECISIONS, name: REASON_CHECK
    DECISION_CHECKS.each do |name, expression|
      add_check_constraint DECISIONS, expression, name: name, validate: false
    end
    add_check_constraint DECISIONS, reason_check_sql(%w[denied needs_correction pending]), name: REASON_CHECK, validate: false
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
