# frozen_string_literal: true

require_relative "support/timekeeping_shift_review_guards"

class CreateTimekeepingShiftReviewTables < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_review_group_reviewers
    timekeeping_shift_corrections
    timekeeping_shift_review_decisions
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_review_group_reviewers
    create_shift_corrections
    create_shift_review_decisions
    execute TimekeepingShiftReviewGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration, "Timekeeping shift review and correction history must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_shift_review_decisions
    drop_table :timekeeping_shift_corrections
    drop_table :timekeeping_review_group_reviewers
    execute "DROP FUNCTION IF EXISTS prevent_timekeeping_shift_review_evidence_mutation()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_review_group_reviewer_lifecycle()"
    execute "DROP FUNCTION IF EXISTS enforce_timekeeping_shift_correction_lineage()"
    execute "DROP FUNCTION IF EXISTS enforce_timekeeping_shift_review_decision_lineage()"
  end

  private

  def create_review_group_reviewers
    create_table :timekeeping_review_group_reviewers do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :review_group_id, null: false
      t.references :user, null: false, foreign_key: { on_delete: :restrict }, index: true
      t.string :status, null: false, default: "active"
      t.references :assigned_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.datetime :assigned_at, null: false
      t.references :revoked_by_user, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.datetime :revoked_at
      t.timestamps

      t.index %i[company_id review_group_id user_id],
        unique: true,
        where: "status = 'active'",
        name: :idx_tk_review_group_reviewers_active_unique
      t.index %i[company_id user_id status],
        name: :idx_tk_review_group_reviewers_company_user_status
      t.index %i[company_id review_group_id status],
        name: :idx_tk_review_group_reviewers_company_group_status

      t.check_constraint "status IN ('active', 'revoked')",
        name: :tk_review_group_reviewers_status_check
      t.check_constraint "(status = 'active' AND revoked_at IS NULL AND revoked_by_user_id IS NULL) OR (status = 'revoked' AND revoked_at IS NOT NULL AND revoked_by_user_id IS NOT NULL)",
        name: :tk_review_group_reviewers_lifecycle_check
    end

    add_foreign_key :timekeeping_review_group_reviewers, :timekeeping_review_groups,
      column: %i[review_group_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_review_group_reviewers_group, on_delete: :restrict
  end

  def create_shift_corrections
    create_table :timekeeping_shift_corrections do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :clock_subject_id, null: false
      t.references :employee, foreign_key: { on_delete: :restrict }, index: true
      t.bigint :shift_id, null: false
      t.bigint :module_switch_id, null: false
      t.bigint :review_group_id, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.integer :revision_number, null: false
      t.bigint :supersedes_correction_id
      t.datetime :corrected_clocked_in_at, null: false
      t.datetime :corrected_clocked_out_at, null: false
      t.date :corrected_clock_in_work_date, null: false
      t.date :corrected_clock_out_work_date, null: false
      t.date :corrected_workweek_started_on, null: false
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.integer :corrected_paid_break_seconds, null: false, default: 0
      t.integer :corrected_unpaid_break_seconds, null: false, default: 0
      t.integer :corrected_worked_seconds, null: false
      t.string :reason, null: false
      t.string :action_key, null: false
      t.string :request_fingerprint, null: false
      t.datetime :recorded_at, null: false
      t.jsonb :metadata, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[id company_id shift_id], unique: true, name: :idx_tk_shift_corrections_tenant_shift_key
      t.index %i[id company_id shift_id revision_number], unique: true, name: :idx_tk_shift_corrections_tenant_shift_rev_key
      t.index %i[company_id shift_id revision_number], unique: true, name: :idx_tk_shift_corrections_shift_revision
      t.index %i[company_id shift_id supersedes_correction_id],
        unique: true,
        where: "supersedes_correction_id IS NOT NULL",
        name: :idx_tk_shift_corrections_supersedes_unique
      t.index %i[company_id clock_subject_id action_key], unique: true, name: :idx_tk_shift_corrections_action_key
      t.index %i[company_id clock_subject_id corrected_workweek_started_on],
        name: :idx_tk_shift_corrections_subject_workweek
      t.index %i[company_id review_group_id recorded_at],
        order: { recorded_at: :desc },
        name: :idx_tk_shift_corrections_group_recorded

      t.check_constraint "revision_number >= 1", name: :tk_shift_corrections_revision_check
      t.check_constraint "(revision_number = 1 AND supersedes_correction_id IS NULL) OR (revision_number > 1 AND supersedes_correction_id IS NOT NULL)",
        name: :tk_shift_corrections_supersedes_check
      t.check_constraint "corrected_clocked_out_at >= corrected_clocked_in_at",
        name: :tk_shift_corrections_interval_check
      t.check_constraint "corrected_clock_out_work_date >= corrected_clock_in_work_date",
        name: :tk_shift_corrections_work_date_check
      t.check_constraint "corrected_workweek_started_on <= corrected_clock_in_work_date",
        name: :tk_shift_corrections_workweek_check
      t.check_constraint "corrected_paid_break_seconds >= 0 AND corrected_unpaid_break_seconds >= 0 AND corrected_worked_seconds >= 0",
        name: :tk_shift_corrections_non_negative_seconds_check
      t.check_constraint "corrected_worked_seconds <= round(EXTRACT(EPOCH FROM (corrected_clocked_out_at - corrected_clocked_in_at)))",
        name: :tk_shift_corrections_worked_bound_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64",
        name: :tk_shift_corrections_timezone_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 1000",
        name: :tk_shift_corrections_reason_check
      t.check_constraint "char_length(btrim(action_key)) BETWEEN 1 AND 128",
        name: :tk_shift_corrections_action_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'",
        name: :tk_shift_corrections_fingerprint_check
    end

    add_foreign_key :timekeeping_shift_corrections, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_shift_corrections_subject, on_delete: :restrict
    add_foreign_key :timekeeping_shift_corrections, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_shift_corrections_shift, on_delete: :restrict
    add_foreign_key :timekeeping_shift_corrections, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_shift_corrections_module_switch, on_delete: :restrict
    add_foreign_key :timekeeping_shift_corrections, :timekeeping_review_groups,
      column: %i[review_group_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_shift_corrections_review_group, on_delete: :restrict
    add_foreign_key :timekeeping_shift_corrections, :timekeeping_shift_corrections,
      column: %i[supersedes_correction_id company_id shift_id], primary_key: %i[id company_id shift_id],
      name: :fk_tk_shift_corrections_supersedes, on_delete: :restrict
  end

  def create_shift_review_decisions
    create_table :timekeeping_shift_review_decisions do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :clock_subject_id, null: false
      t.references :employee, foreign_key: { on_delete: :restrict }, index: true
      t.bigint :shift_id, null: false
      t.bigint :module_switch_id, null: false
      t.bigint :review_group_id, null: false
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.integer :decision_number, null: false
      t.bigint :supersedes_decision_id
      t.bigint :shift_correction_id
      t.integer :target_source_revision, null: false, default: 0
      t.string :review_status, null: false
      t.string :overtime_authorization_status, null: false, default: "not_applicable"
      t.integer :compensable_worked_seconds, null: false
      t.string :reason, null: false
      t.string :action_key, null: false
      t.string :request_fingerprint, null: false
      t.datetime :decided_at, null: false
      t.jsonb :metadata, null: false, default: {}
      t.datetime :created_at, null: false

      t.index %i[id company_id shift_id], unique: true, name: :idx_tk_shift_review_decisions_tenant_shift_key
      t.index %i[company_id shift_id decision_number], unique: true, name: :idx_tk_shift_review_decisions_shift_number
      t.index %i[company_id shift_id supersedes_decision_id],
        unique: true,
        where: "supersedes_decision_id IS NOT NULL",
        name: :idx_tk_shift_review_decisions_supersedes_unique
      t.index %i[company_id clock_subject_id action_key], unique: true, name: :idx_tk_shift_review_decisions_action_key
      t.index %i[company_id review_group_id decided_at],
        order: { decided_at: :desc },
        name: :idx_tk_shift_review_decisions_group_decided

      t.check_constraint "decision_number >= 1", name: :tk_shift_review_decisions_number_check
      t.check_constraint "(decision_number = 1 AND supersedes_decision_id IS NULL) OR (decision_number > 1 AND supersedes_decision_id IS NOT NULL)",
        name: :tk_shift_review_decisions_supersedes_check
      t.check_constraint "(target_source_revision = 0 AND shift_correction_id IS NULL) OR (target_source_revision > 0 AND shift_correction_id IS NOT NULL)",
        name: :tk_shift_review_decisions_source_revision_check
      t.check_constraint "review_status IN ('approved', 'denied', 'needs_correction')",
        name: :tk_shift_review_decisions_review_status_check
      t.check_constraint "overtime_authorization_status IN ('not_applicable', 'pending', 'approved', 'denied_unauthorized')",
        name: :tk_shift_review_decisions_ot_status_check
      t.check_constraint "compensable_worked_seconds >= 0",
        name: :tk_shift_review_decisions_compensable_seconds_check
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 1000",
        name: :tk_shift_review_decisions_reason_check
      t.check_constraint "char_length(btrim(action_key)) BETWEEN 1 AND 128",
        name: :tk_shift_review_decisions_action_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'",
        name: :tk_shift_review_decisions_fingerprint_check
    end

    add_foreign_key :timekeeping_shift_review_decisions, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_shift_review_decisions_subject, on_delete: :restrict
    add_foreign_key :timekeeping_shift_review_decisions, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_shift_review_decisions_shift, on_delete: :restrict
    add_foreign_key :timekeeping_shift_review_decisions, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_shift_review_decisions_module_switch, on_delete: :restrict
    add_foreign_key :timekeeping_shift_review_decisions, :timekeeping_review_groups,
      column: %i[review_group_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_shift_review_decisions_review_group, on_delete: :restrict
    add_foreign_key :timekeeping_shift_review_decisions, :timekeeping_shift_corrections,
      column: %i[shift_correction_id company_id shift_id target_source_revision],
      primary_key: %i[id company_id shift_id revision_number],
      name: :fk_tk_shift_review_decisions_correction, on_delete: :restrict
    add_foreign_key :timekeeping_shift_review_decisions, :timekeeping_shift_review_decisions,
      column: %i[supersedes_decision_id company_id shift_id], primary_key: %i[id company_id shift_id],
      name: :fk_tk_shift_review_decisions_supersedes, on_delete: :restrict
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
