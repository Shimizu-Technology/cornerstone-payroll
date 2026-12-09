# frozen_string_literal: true

# Work lines for Cornerstone practice time (p2.03).
#
# A worker splits a completed clock session across clients, categories and
# tasks, or logs a day as duration-only lines (Log my day). Each line can
# carry a month, quarter or year service period for profitability reporting.
# timekeeping_work_logs is one split or day log; every change appends a
# revision (timekeeping_work_log_revisions) with its own lines
# (timekeeping_work_lines), so a correction never rewrites what the worker
# submitted. timekeeping_work_detail_settings holds each company's
# required-details date and task-required setting.
#
# Lines allocate time for costing only: pay still comes from the clock.
require_relative "support/timekeeping_work_line_guards"

class CreateTimekeepingWorkLines < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_work_detail_settings
    timekeeping_work_logs
    timekeeping_work_log_revisions
    timekeeping_work_lines
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_settings
    create_logs
    create_revisions
    create_lines
    execute TimekeepingWorkLineGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.reverse.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Work lines and required-detail settings must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_work_lines
    drop_table :timekeeping_work_log_revisions
    drop_table :timekeeping_work_logs
    drop_table :timekeeping_work_detail_settings
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_work_log()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_work_detail_settings()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_work_line_evidence()"
  end

  private

  def create_settings
    create_table :timekeeping_work_detail_settings do |t|
      t.references :company, null: false, index: { unique: true, name: :idx_tk_work_detail_settings_company },
        foreign_key: { on_delete: :restrict }
      # Completed lines dated on or after this need a client and a category.
      t.date :required_from
      # With required_from set, a line also needs a task when its category has active tasks.
      t.boolean :task_required, null: false, default: false
      t.integer :version, null: false, default: 1
      t.references :updated_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.check_constraint "version >= 1", name: :tk_work_detail_settings_version_check
    end
  end

  def create_logs
    create_table :timekeeping_work_logs do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.string :kind, null: false
      t.bigint :shift_id
      t.date :work_date, null: false
      t.references :created_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.integer :current_revision_number, null: false, default: 1
      t.integer :total_minutes, null: false
      t.string :review_status, null: false
      t.references :reviewed_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :reviewed_at
      t.integer :version, null: false, default: 1
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_work_logs_tenant_key
      t.index %i[company_id shift_id], unique: true, where: "shift_id IS NOT NULL", name: :idx_tk_work_logs_one_per_shift
      t.index %i[company_id employee_id work_date], name: :idx_tk_work_logs_employee_date
      t.index %i[company_id work_date], name: :idx_tk_work_logs_company_date

      t.check_constraint "kind IN ('shift_split', 'day_log')", name: :tk_work_logs_kind_check
      t.check_constraint "(kind = 'shift_split') = (shift_id IS NOT NULL)", name: :tk_work_logs_shift_check
      t.check_constraint "total_minutes BETWEEN 1 AND 1440", name: :tk_work_logs_total_minutes_check
      t.check_constraint "current_revision_number >= 1 AND version >= 1", name: :tk_work_logs_counter_check
      t.check_constraint <<~SQL.squish, name: :tk_work_logs_review_check
        (kind = 'shift_split' AND review_status = 'not_required' AND reviewed_by_user_id IS NULL AND reviewed_at IS NULL)
        OR (kind = 'day_log' AND review_status = 'pending' AND reviewed_by_user_id IS NULL AND reviewed_at IS NULL)
        OR (kind = 'day_log' AND review_status = 'approved' AND reviewed_by_user_id IS NOT NULL AND reviewed_at IS NOT NULL)
      SQL
    end

    add_foreign_key :timekeeping_work_logs, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_work_logs_subject, on_delete: :restrict
    add_foreign_key :timekeeping_work_logs, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_work_logs_shift, on_delete: :restrict
  end

  def create_revisions
    create_table :timekeeping_work_log_revisions do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :work_log_id, null: false
      t.integer :revision_number, null: false
      t.references :author_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :author_kind, null: false
      t.text :reason
      t.integer :total_minutes, null: false
      t.string :action_key, null: false
      t.string :request_fingerprint, null: false
      t.datetime :created_at, null: false

      t.index %i[work_log_id revision_number], unique: true, name: :idx_tk_work_log_revisions_number
      t.index %i[id work_log_id company_id], unique: true, name: :idx_tk_work_log_revisions_tenant_key
      t.index %i[company_id author_user_id action_key], unique: true, name: :idx_tk_work_log_revisions_scoped_key

      t.check_constraint "revision_number >= 1", name: :tk_work_log_revisions_number_check
      t.check_constraint "author_kind IN ('worker', 'reviewer')", name: :tk_work_log_revisions_author_kind_check
      t.check_constraint "author_kind = 'worker' OR char_length(btrim(reason)) BETWEEN 1 AND 500",
        name: :tk_work_log_revisions_reason_check
      t.check_constraint "total_minutes BETWEEN 1 AND 1440", name: :tk_work_log_revisions_total_minutes_check
      t.check_constraint "action_key ~ '^[A-Za-z0-9._:-]{1,128}$'", name: :tk_work_log_revisions_action_key_check
      t.check_constraint "request_fingerprint ~ '^[0-9a-f]{64}$'", name: :tk_work_log_revisions_fingerprint_check
    end

    add_foreign_key :timekeeping_work_log_revisions, :timekeeping_work_logs,
      column: %i[work_log_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_work_log_revisions_log, on_delete: :restrict
  end

  def create_lines
    create_table :timekeeping_work_lines do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :work_log_id, null: false
      t.bigint :revision_id, null: false
      t.integer :position, null: false
      t.integer :minutes, null: false
      t.date :work_date, null: false
      t.bigint :client_choice_id
      t.bigint :category_choice_id
      t.bigint :task_choice_id
      t.string :client_name_snapshot
      t.string :category_name_snapshot
      t.string :task_name_snapshot
      t.bigint :client_source_id
      t.bigint :category_source_id
      t.bigint :task_source_id
      t.boolean :internal_client, null: false, default: false
      t.string :catalog_revision
      t.string :period_type
      t.date :period_start
      t.text :description
      t.datetime :created_at, null: false

      t.index %i[revision_id position], unique: true, name: :idx_tk_work_lines_revision_position
      t.index %i[company_id work_date], name: :idx_tk_work_lines_company_date
      t.index %i[company_id client_choice_id], name: :idx_tk_work_lines_client
      t.index %i[work_log_id company_id], name: :idx_tk_work_lines_log

      t.check_constraint "position BETWEEN 1 AND 30", name: :tk_work_lines_position_check
      t.check_constraint "minutes BETWEEN 1 AND 1440", name: :tk_work_lines_minutes_check
      t.check_constraint <<~SQL.squish, name: :tk_work_lines_client_check
        (client_choice_id IS NULL) = (client_name_snapshot IS NULL) AND (client_choice_id IS NULL) = (client_source_id IS NULL)
        AND (client_choice_id IS NOT NULL OR internal_client = false)
      SQL
      t.check_constraint "(category_choice_id IS NULL) = (category_name_snapshot IS NULL) AND (category_choice_id IS NULL) = (category_source_id IS NULL)",
        name: :tk_work_lines_category_check
      t.check_constraint "(task_choice_id IS NULL) = (task_name_snapshot IS NULL) AND (task_choice_id IS NULL) = (task_source_id IS NULL)",
        name: :tk_work_lines_task_check
      t.check_constraint "(category_choice_id IS NULL OR client_choice_id IS NOT NULL) AND (task_choice_id IS NULL OR category_choice_id IS NOT NULL)",
        name: :tk_work_lines_hierarchy_check
      t.check_constraint "(client_choice_id IS NULL) = (catalog_revision IS NULL)", name: :tk_work_lines_catalog_check
      t.check_constraint <<~SQL.squish, name: :tk_work_lines_period_check
        (period_type IS NULL AND period_start IS NULL)
        OR (period_type = 'month' AND EXTRACT(DAY FROM period_start) = 1)
        OR (period_type = 'quarter' AND EXTRACT(DAY FROM period_start) = 1 AND EXTRACT(MONTH FROM period_start) IN (1, 4, 7, 10))
        OR (period_type = 'year' AND EXTRACT(DAY FROM period_start) = 1 AND EXTRACT(MONTH FROM period_start) = 1)
      SQL
      t.check_constraint "description IS NULL OR char_length(btrim(description)) BETWEEN 1 AND 500",
        name: :tk_work_lines_description_check
    end

    add_foreign_key :timekeeping_work_lines, :timekeeping_work_log_revisions,
      column: %i[revision_id work_log_id company_id], primary_key: %i[id work_log_id company_id],
      name: :fk_tk_work_lines_revision, on_delete: :restrict
    %i[client category task].each do |kind|
      add_foreign_key :timekeeping_work_lines, :timekeeping_practice_choices,
        column: [ "#{kind}_choice_id", "company_id" ], primary_key: %i[id company_id],
        name: "fk_tk_work_lines_#{kind}_choice", on_delete: :restrict
    end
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
