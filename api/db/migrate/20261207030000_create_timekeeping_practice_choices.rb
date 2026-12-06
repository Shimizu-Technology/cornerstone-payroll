# frozen_string_literal: true

# Client, category and task choices for the Cornerstone practice clock.
# Cornerstone Tax stays the one place those lists are edited. Payroll mirrors
# them (timekeeping_practice_choices, refreshed from the signed work choices
# feed; timekeeping_practice_choice_syncs records each company's last refresh)
# and records which choices new time was started under
# (timekeeping_work_attributions). Attribution rows are append-only and keep
# the names and Tax ids used at the time, so a later rename, archive or merge
# never rewrites old work.
require_relative "support/timekeeping_practice_choice_guards"

class CreateTimekeepingPracticeChoices < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_practice_choices
    timekeeping_practice_choice_syncs
    timekeeping_work_attributions
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_choices
    create_syncs
    create_attributions
    install_guards
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_work_attributions)")
      raise ActiveRecord::IrreversibleMigration, "Work attribution history must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_work_attributions
    drop_table :timekeeping_practice_choice_syncs
    drop_table :timekeeping_practice_choices
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_practice_choice_identity()"
  end

  private

  def create_choices
    create_table :timekeeping_practice_choices do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :source_instance, null: false, default: "cornerstone_tax"
      t.string :kind, null: false
      t.bigint :source_id, null: false
      t.bigint :parent_source_id
      t.string :name, null: false
      t.string :status, null: false, default: "active"
      t.boolean :internal, null: false, default: false
      t.string :system_kind
      t.bigint :merged_into_source_id
      t.bigint :current_source_id
      t.datetime :status_effective_at
      # Tax's own order for categories and tasks (clients are listed by name).
      t.integer :position
      t.string :first_seen_revision, null: false
      t.string :last_seen_revision, null: false
      t.datetime :last_synced_at, null: false
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_tk_practice_choices_tenant_key
      t.index %i[company_id source_instance kind source_id], unique: true, name: :idx_tk_practice_choices_source
      t.index %i[company_id kind status], name: :idx_tk_practice_choices_company_kind_status
      t.check_constraint "kind IN ('client', 'category', 'task')", name: :tk_practice_choices_kind_check
      t.check_constraint "status IN ('active', 'archived', 'merged')", name: :tk_practice_choices_status_check
      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 240", name: :tk_practice_choices_name_check
      t.check_constraint "(kind = 'task') = (parent_source_id IS NOT NULL)", name: :tk_practice_choices_parent_check
      t.check_constraint "status <> 'merged' OR kind = 'client'", name: :tk_practice_choices_merged_client_check
      t.check_constraint "(status = 'merged') OR (merged_into_source_id IS NULL)", name: :tk_practice_choices_merge_target_check
    end
  end

  def create_syncs
    create_table :timekeeping_practice_choice_syncs do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :source_instance, null: false, default: "cornerstone_tax"
      t.string :status, null: false
      t.string :catalog_revision
      t.datetime :last_attempted_at, null: false
      t.datetime :last_succeeded_at
      t.string :last_error_code
      t.string :last_error_message, limit: 500
      t.jsonb :counts, null: false, default: {}
      t.references :requested_by_user, foreign_key: { to_table: :users, on_delete: :nullify }
      t.timestamps

      t.index %i[company_id source_instance], unique: true, name: :idx_tk_practice_choice_syncs_company
      t.check_constraint "status IN ('succeeded', 'failed')", name: :tk_practice_choice_syncs_status_check
      t.check_constraint "status <> 'succeeded' OR (catalog_revision IS NOT NULL AND last_succeeded_at IS NOT NULL)",
        name: :tk_practice_choice_syncs_success_check
    end
  end

  def create_attributions
    create_table :timekeeping_work_attributions do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :shift_id, null: false
      t.bigint :punch_id, null: false
      t.bigint :client_choice_id, null: false
      t.bigint :category_choice_id
      t.bigint :task_choice_id
      t.string :client_name_snapshot, null: false
      t.string :category_name_snapshot
      t.string :task_name_snapshot
      t.boolean :internal_client, null: false, default: false
      t.bigint :client_source_id, null: false
      t.bigint :category_source_id
      t.bigint :task_source_id
      t.string :catalog_revision, null: false
      t.datetime :recorded_at, null: false
      t.date :work_date, null: false
      t.datetime :created_at, null: false

      t.index :punch_id, unique: true, name: :idx_tk_work_attributions_unique_punch
      t.index %i[company_id shift_id], name: :idx_tk_work_attributions_shift
      t.index %i[company_id client_choice_id], name: :idx_tk_work_attributions_client
      t.index %i[company_id work_date], name: :idx_tk_work_attributions_company_date
      t.check_constraint "char_length(btrim(client_name_snapshot)) BETWEEN 1 AND 240", name: :tk_work_attributions_client_name_check
      t.check_constraint "(category_choice_id IS NULL) = (category_name_snapshot IS NULL) AND (category_choice_id IS NULL) = (category_source_id IS NULL)",
        name: :tk_work_attributions_category_check
      t.check_constraint "(task_choice_id IS NULL) = (task_name_snapshot IS NULL) AND (task_choice_id IS NULL) = (task_source_id IS NULL)",
        name: :tk_work_attributions_task_check
      t.check_constraint "task_choice_id IS NULL OR category_choice_id IS NOT NULL", name: :tk_work_attributions_task_category_check
    end

    add_foreign_key :timekeeping_work_attributions, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_work_attributions_subject, on_delete: :restrict
    add_foreign_key :timekeeping_work_attributions, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_work_attributions_shift, on_delete: :restrict
    add_foreign_key :timekeeping_work_attributions, :timekeeping_punches,
      column: %i[punch_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_work_attributions_punch, on_delete: :restrict
    %i[client category task].each do |kind|
      add_foreign_key :timekeeping_work_attributions, :timekeeping_practice_choices,
        column: [ "#{kind}_choice_id", "company_id" ], primary_key: %i[id company_id],
        name: "fk_tk_work_attributions_#{kind}_choice", on_delete: :restrict
    end
  end

  def install_guards
    execute TimekeepingPracticeChoiceGuards.schema_sql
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
