# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/practice_operations_guards"

# Phase 2 build-ahead (#977): non-payroll Operations Boards (recurring
# operation templates, their tasks, per-client assignments, generated cycles
# and cycle tasks) and the Daily Task Board. Every table is an isolated Tax
# table: organization_id NOT NULL, row level security enabled and forced here
# with the Tax staff and Tax system policies, never a Payroll protected table.
#
# Every cross-table reference is a composite (id, organization_id) foreign
# key, including users for assignees and creators, so nothing here can point
# into another organization; the ID arrays (template dependencies, excluded
# template tasks, task dependencies) are checked by PracticeOperationsGuards.
# The arrays stay bigint[] of native IDs so the Phase 4 importer can remap
# legacy IDs through legacy_tax_id_mappings (practice_operation_template_task).
#
# Payroll runs stay on the Payroll Run Board: a payroll-category template,
# assignment or cycle must be legacy_readonly (migrated history only), and
# legacy_readonly rows are written only in the Tax system scope.
#
# linked_time_entry_id points at a native time entry, owned by the
# timekeeping move and not yet in this database, so it has no foreign key
# yet; legacy_time_entry_id keeps the old system's ID for traceability.
class CreatePracticeOperationsAndDailyTasks < ActiveRecord::Migration[8.1]
  TABLES = PracticeOperationsGuards::TABLES
  CATEGORIES = %w[payroll bookkeeping compliance general custom].freeze
  RECURRENCES = %w[weekly biweekly monthly quarterly annually custom].freeze
  TASK_STATUSES = %w[not_started in_progress blocked done].freeze
  DAILY_STATUSES = %w[
    not_started in_progress in_review pending_info ready_to_file ready_for_signature filed_with_drt filed_with_irs completed other
  ].freeze
  DAILY_DONE_STATUSES = %w[completed filed_with_drt filed_with_irs].freeze
  PRIORITIES = %w[low normal high urgent].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :practice_operation_templates do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :name, null: false
      t.text :description
      t.string :category, null: false, default: "general"
      t.string :recurrence_type, null: false, default: "monthly"
      t.integer :recurrence_interval
      t.boolean :auto_generate, null: false, default: true
      t.boolean :is_active, null: false, default: true
      t.bigint :created_by_id
      t.boolean :legacy_readonly, null: false, default: false
      t.string :legacy_source_id
      t.timestamps null: false

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 120", name: "practice_operation_templates_name_check"
      t.check_constraint "description IS NULL OR char_length(description) <= 2000",
        name: "practice_operation_templates_description_check"
      t.check_constraint "category IN (#{quoted(CATEGORIES)})", name: "practice_operation_templates_category_check"
      t.check_constraint "category <> 'payroll' OR legacy_readonly", name: "practice_operation_templates_payroll_legacy_only"
      t.check_constraint "NOT legacy_readonly OR (NOT is_active AND NOT auto_generate)",
        name: "practice_operation_templates_legacy_inactive"
      t.check_constraint "recurrence_type IN (#{quoted(RECURRENCES)})", name: "practice_operation_templates_recurrence_check"
      t.check_constraint "recurrence_interval IS NULL OR recurrence_interval BETWEEN 1 AND 366",
        name: "practice_operation_templates_interval_check"
      t.check_constraint "recurrence_type <> 'custom' OR recurrence_interval IS NOT NULL",
        name: "practice_operation_templates_custom_interval"
      legacy_source_check(t, :practice_operation_templates)
    end
    add_index :practice_operation_templates, %i[id organization_id], unique: true, name: "idx_practice_operation_templates_tenant_key"
    add_index :practice_operation_templates, "organization_id, lower(name)", unique: true,
      name: "idx_practice_operation_templates_org_name"
    add_index :practice_operation_templates, %i[organization_id category is_active], name: "idx_practice_operation_templates_org_category"
    legacy_source_index(:practice_operation_templates)
    add_tenant_foreign_key :practice_operation_templates, :users, :created_by_id

    create_table :practice_operation_template_tasks do |t|
      t.bigint :organization_id, null: false
      t.bigint :practice_operation_template_id, null: false
      t.string :title, null: false
      t.text :description
      t.integer :position, null: false, default: 0
      t.bigint :dependency_template_task_ids, array: true, null: false, default: []
      t.integer :due_offset_value
      t.string :due_offset_unit
      t.string :due_offset_from
      t.bigint :default_assignee_id
      t.boolean :evidence_required, null: false, default: false
      t.boolean :is_active, null: false, default: true
      t.boolean :legacy_readonly, null: false, default: false
      t.string :legacy_source_id
      t.timestamps null: false

      t.check_constraint "char_length(btrim(title)) BETWEEN 1 AND 200", name: "practice_operation_template_tasks_title_check"
      t.check_constraint "description IS NULL OR char_length(description) <= 2000",
        name: "practice_operation_template_tasks_description_check"
      t.check_constraint "position BETWEEN 0 AND 10000", name: "practice_operation_template_tasks_position_check"
      t.check_constraint "due_offset_value IS NULL OR due_offset_value BETWEEN -366 AND 366",
        name: "practice_operation_template_tasks_offset_value_check"
      t.check_constraint "due_offset_unit IS NULL OR due_offset_unit IN ('days', 'business_days')",
        name: "practice_operation_template_tasks_offset_unit_check"
      t.check_constraint "due_offset_from IS NULL OR due_offset_from IN ('period_start', 'period_end')",
        name: "practice_operation_template_tasks_offset_from_check"
      t.check_constraint <<~SQL.squish, name: "practice_operation_template_tasks_offset_together"
        (due_offset_value IS NULL AND due_offset_unit IS NULL AND due_offset_from IS NULL)
        OR (due_offset_value IS NOT NULL AND due_offset_unit IS NOT NULL AND due_offset_from IS NOT NULL)
      SQL
      legacy_source_check(t, :practice_operation_template_tasks)
    end
    add_index :practice_operation_template_tasks, %i[id organization_id], unique: true,
      name: "idx_practice_operation_template_tasks_tenant_key"
    add_index :practice_operation_template_tasks, "practice_operation_template_id, organization_id, lower(title)", unique: true,
      name: "idx_practice_operation_template_tasks_template_title"
    add_index :practice_operation_template_tasks, %i[organization_id practice_operation_template_id position],
      name: "idx_practice_operation_template_tasks_order"
    add_index :practice_operation_template_tasks, %i[default_assignee_id organization_id], where: "default_assignee_id IS NOT NULL",
      name: "idx_practice_operation_template_tasks_assignee"
    legacy_source_index(:practice_operation_template_tasks)
    add_tenant_foreign_key :practice_operation_template_tasks, :practice_operation_templates, :practice_operation_template_id
    add_tenant_foreign_key :practice_operation_template_tasks, :users, :default_assignee_id

    create_table :practice_client_operation_assignments do |t|
      t.bigint :organization_id, null: false
      t.bigint :tax_client_id, null: false
      t.bigint :practice_operation_template_id, null: false
      t.string :cadence_type
      t.integer :cadence_interval
      t.date :cadence_anchor
      t.bigint :excluded_template_task_ids, array: true, null: false, default: []
      t.date :active_from
      t.date :active_until
      t.boolean :is_active, null: false, default: true
      t.boolean :auto_generate, null: false, default: true
      t.bigint :created_by_id
      t.boolean :legacy_readonly, null: false, default: false
      t.string :legacy_source_id
      t.timestamps null: false

      t.check_constraint "cadence_type IS NULL OR cadence_type IN (#{quoted(RECURRENCES)})",
        name: "practice_client_operation_assignments_cadence_check"
      t.check_constraint "cadence_interval IS NULL OR cadence_interval BETWEEN 1 AND 366",
        name: "practice_client_operation_assignments_interval_check"
      t.check_constraint "cadence_type IS DISTINCT FROM 'custom' OR cadence_interval IS NOT NULL",
        name: "practice_client_operation_assignments_custom_interval"
      t.check_constraint "cardinality(excluded_template_task_ids) <= 200",
        name: "practice_client_operation_assignments_excluded_check"
      t.check_constraint "active_from IS NULL OR active_until IS NULL OR active_until >= active_from",
        name: "practice_client_operation_assignments_window_check"
      t.check_constraint "NOT legacy_readonly OR (NOT is_active AND NOT auto_generate)",
        name: "practice_client_operation_assignments_legacy_inactive"
      legacy_source_check(t, :practice_client_operation_assignments)
    end
    add_index :practice_client_operation_assignments, %i[id organization_id], unique: true,
      name: "idx_practice_client_operation_assignments_tenant_key"
    add_index :practice_client_operation_assignments, %i[organization_id tax_client_id practice_operation_template_id], unique: true,
      name: "idx_practice_client_operation_assignments_unique"
    add_index :practice_client_operation_assignments, %i[practice_operation_template_id organization_id],
      name: "idx_practice_client_operation_assignments_template"
    add_index :practice_client_operation_assignments, %i[tax_client_id organization_id],
      name: "idx_practice_client_operation_assignments_client"
    add_index :practice_client_operation_assignments, %i[organization_id is_active auto_generate],
      name: "idx_practice_client_operation_assignments_auto"
    legacy_source_index(:practice_client_operation_assignments)
    add_tenant_foreign_key :practice_client_operation_assignments, :tax_clients, :tax_client_id
    add_tenant_foreign_key :practice_client_operation_assignments, :practice_operation_templates, :practice_operation_template_id
    add_tenant_foreign_key :practice_client_operation_assignments, :users, :created_by_id

    create_table :practice_operation_cycles do |t|
      t.bigint :organization_id, null: false
      t.bigint :tax_client_id, null: false
      t.bigint :practice_operation_template_id, null: false
      t.bigint :practice_client_operation_assignment_id
      t.string :category, null: false
      t.string :cycle_label, null: false
      t.date :period_start, null: false
      t.date :period_end, null: false
      t.string :period_key, null: false
      t.date :due_on
      t.string :status, null: false, default: "active"
      t.string :generation_mode, null: false, default: "manual"
      t.timestamptz :generated_at
      t.bigint :generated_by_id
      t.boolean :legacy_readonly, null: false, default: false
      t.string :legacy_source_id
      t.timestamps null: false

      t.check_constraint "category IN (#{quoted(CATEGORIES)})", name: "practice_operation_cycles_category_check"
      t.check_constraint "category <> 'payroll' OR legacy_readonly", name: "practice_operation_cycles_payroll_legacy_only"
      t.check_constraint "char_length(btrim(cycle_label)) BETWEEN 1 AND 300", name: "practice_operation_cycles_label_check"
      t.check_constraint "period_end >= period_start", name: "practice_operation_cycles_period_check"
      t.check_constraint "period_key ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[.][.][0-9]{4}-[0-9]{2}-[0-9]{2}$'",
        name: "practice_operation_cycles_period_key_check"
      t.check_constraint "status IN ('active', 'completed', 'cancelled')", name: "practice_operation_cycles_status_check"
      t.check_constraint "generation_mode IN ('auto', 'manual', 'legacy_import')", name: "practice_operation_cycles_mode_check"
      t.check_constraint "generation_mode <> 'legacy_import' OR legacy_readonly OR legacy_source_id IS NOT NULL",
        name: "practice_operation_cycles_legacy_mode"
      legacy_source_check(t, :practice_operation_cycles)
    end
    add_index :practice_operation_cycles, %i[id organization_id], unique: true, name: "idx_practice_operation_cycles_tenant_key"
    # One cycle per client, template and period, so generating twice (or
    # concurrently) never duplicates a cycle.
    add_index :practice_operation_cycles, %i[organization_id tax_client_id practice_operation_template_id period_key], unique: true,
      name: "idx_practice_operation_cycles_unique_period"
    add_index :practice_operation_cycles, %i[tax_client_id organization_id period_start],
      name: "idx_practice_operation_cycles_client"
    add_index :practice_operation_cycles, %i[practice_operation_template_id organization_id],
      name: "idx_practice_operation_cycles_template"
    add_index :practice_operation_cycles, %i[practice_client_operation_assignment_id organization_id],
      where: "practice_client_operation_assignment_id IS NOT NULL", name: "idx_practice_operation_cycles_assignment"
    add_index :practice_operation_cycles, %i[organization_id status category due_on], name: "idx_practice_operation_cycles_board"
    legacy_source_index(:practice_operation_cycles)
    add_tenant_foreign_key :practice_operation_cycles, :tax_clients, :tax_client_id
    add_tenant_foreign_key :practice_operation_cycles, :practice_operation_templates, :practice_operation_template_id
    add_tenant_foreign_key :practice_operation_cycles, :practice_client_operation_assignments,
      :practice_client_operation_assignment_id
    add_tenant_foreign_key :practice_operation_cycles, :users, :generated_by_id

    create_table :practice_operation_tasks do |t|
      t.bigint :organization_id, null: false
      t.bigint :practice_operation_cycle_id, null: false
      t.bigint :practice_operation_template_task_id
      t.string :title, null: false
      t.text :description
      t.integer :position, null: false, default: 0
      t.bigint :dependency_task_ids, array: true, null: false, default: []
      t.date :due_on
      t.bigint :assigned_to_id
      t.string :status, null: false, default: "not_started"
      t.timestamptz :started_at
      t.timestamptz :completed_at
      t.bigint :completed_by_id
      t.boolean :evidence_required, null: false, default: false
      t.text :evidence_note
      t.string :proof_url
      t.text :notes
      t.bigint :linked_time_entry_id
      t.bigint :legacy_time_entry_id
      t.boolean :legacy_readonly, null: false, default: false
      t.string :legacy_source_id
      t.timestamps null: false

      t.check_constraint "char_length(btrim(title)) BETWEEN 1 AND 200", name: "practice_operation_tasks_title_check"
      t.check_constraint "description IS NULL OR char_length(description) <= 2000", name: "practice_operation_tasks_description_check"
      t.check_constraint "position BETWEEN 0 AND 10000", name: "practice_operation_tasks_position_check"
      t.check_constraint "status IN (#{quoted(TASK_STATUSES)})", name: "practice_operation_tasks_status_check"
      t.check_constraint "(status = 'done') = (completed_at IS NOT NULL)", name: "practice_operation_tasks_completed_check"
      t.check_constraint "completed_by_id IS NULL OR status = 'done'", name: "practice_operation_tasks_completed_by_check"
      # Completing a task that needs evidence takes a note or a proof link;
      # migrated history keeps what it had.
      t.check_constraint <<~SQL.squish, name: "practice_operation_tasks_evidence_required"
        legacy_readonly OR NOT evidence_required OR status <> 'done'
        OR coalesce(char_length(btrim(evidence_note)), 0) >= 1 OR proof_url IS NOT NULL
      SQL
      t.check_constraint "evidence_note IS NULL OR char_length(evidence_note) <= 5000",
        name: "practice_operation_tasks_evidence_note_check"
      t.check_constraint "proof_url IS NULL OR (char_length(proof_url) <= 2000 AND proof_url ~ '^https://[^[:space:]]+$')",
        name: "practice_operation_tasks_proof_url_check"
      t.check_constraint "notes IS NULL OR char_length(notes) <= 10000", name: "practice_operation_tasks_notes_check"
      t.check_constraint "linked_time_entry_id IS NULL OR linked_time_entry_id > 0", name: "practice_operation_tasks_time_entry_check"
      t.check_constraint "legacy_time_entry_id IS NULL OR legacy_time_entry_id > 0",
        name: "practice_operation_tasks_legacy_time_entry_check"
      legacy_source_check(t, :practice_operation_tasks)
    end
    add_index :practice_operation_tasks, %i[id organization_id], unique: true, name: "idx_practice_operation_tasks_tenant_key"
    add_index :practice_operation_tasks, %i[practice_operation_cycle_id organization_id position],
      name: "idx_practice_operation_tasks_cycle_order"
    add_index :practice_operation_tasks, %i[practice_operation_template_task_id organization_id],
      where: "practice_operation_template_task_id IS NOT NULL", name: "idx_practice_operation_tasks_template_task"
    add_index :practice_operation_tasks, %i[organization_id assigned_to_id status], name: "idx_practice_operation_tasks_assignee"
    add_index :practice_operation_tasks, %i[completed_by_id organization_id], where: "completed_by_id IS NOT NULL",
      name: "idx_practice_operation_tasks_completed_by"
    add_index :practice_operation_tasks, %i[organization_id linked_time_entry_id], unique: true,
      where: "linked_time_entry_id IS NOT NULL", name: "idx_practice_operation_tasks_time_entry"
    add_index :practice_operation_tasks, %i[organization_id legacy_time_entry_id], where: "legacy_time_entry_id IS NOT NULL",
      name: "idx_practice_operation_tasks_legacy_time_entry"
    legacy_source_index(:practice_operation_tasks)
    add_tenant_foreign_key :practice_operation_tasks, :practice_operation_cycles, :practice_operation_cycle_id
    add_tenant_foreign_key :practice_operation_tasks, :practice_operation_template_tasks, :practice_operation_template_task_id
    add_tenant_foreign_key :practice_operation_tasks, :users, :assigned_to_id
    add_tenant_foreign_key :practice_operation_tasks, :users, :completed_by_id

    create_table :practice_daily_tasks do |t|
      t.bigint :organization_id, null: false
      t.date :task_date, null: false
      t.string :title, null: false
      t.text :description
      t.string :priority, null: false, default: "normal"
      t.string :status, null: false, default: "not_started"
      t.integer :position, null: false, default: 0
      t.date :due_on
      t.bigint :assigned_to_id
      t.bigint :created_by_id
      t.timestamptz :completed_at
      t.bigint :completed_by_id
      t.bigint :tax_client_id
      t.bigint :practice_service_type_id
      t.bigint :tax_return_id
      t.bigint :copied_from_id
      t.string :legacy_source_id
      t.timestamps null: false

      t.check_constraint "task_date BETWEEN DATE '2000-01-01' AND DATE '2100-12-31'", name: "practice_daily_tasks_task_date_check"
      t.check_constraint "due_on IS NULL OR due_on BETWEEN DATE '2000-01-01' AND DATE '2100-12-31'",
        name: "practice_daily_tasks_due_on_check"
      t.check_constraint "char_length(btrim(title)) BETWEEN 1 AND 300", name: "practice_daily_tasks_title_check"
      t.check_constraint "description IS NULL OR char_length(description) <= 5000", name: "practice_daily_tasks_description_check"
      t.check_constraint "priority IN (#{quoted(PRIORITIES)})", name: "practice_daily_tasks_priority_check"
      t.check_constraint "status IN (#{quoted(DAILY_STATUSES)})", name: "practice_daily_tasks_status_check"
      t.check_constraint "(status IN (#{quoted(DAILY_DONE_STATUSES)})) = (completed_at IS NOT NULL)",
        name: "practice_daily_tasks_completed_check"
      t.check_constraint "completed_by_id IS NULL OR completed_at IS NOT NULL", name: "practice_daily_tasks_completed_by_check"
      t.check_constraint "position BETWEEN 0 AND 100000", name: "practice_daily_tasks_position_check"
      t.check_constraint "copied_from_id IS NULL OR copied_from_id <> id", name: "practice_daily_tasks_copied_not_self"
      legacy_source_check(t, :practice_daily_tasks)
    end
    add_index :practice_daily_tasks, %i[id organization_id], unique: true, name: "idx_practice_daily_tasks_tenant_key"
    add_index :practice_daily_tasks, %i[organization_id task_date position], name: "idx_practice_daily_tasks_board"
    add_index :practice_daily_tasks, %i[organization_id assigned_to_id task_date], name: "idx_practice_daily_tasks_assignee"
    add_index :practice_daily_tasks, %i[organization_id status due_on], name: "idx_practice_daily_tasks_status_due"
    add_index :practice_daily_tasks, %i[tax_client_id organization_id], where: "tax_client_id IS NOT NULL",
      name: "idx_practice_daily_tasks_client"
    add_index :practice_daily_tasks, %i[tax_return_id organization_id], where: "tax_return_id IS NOT NULL",
      name: "idx_practice_daily_tasks_return"
    add_index :practice_daily_tasks, %i[practice_service_type_id organization_id], where: "practice_service_type_id IS NOT NULL",
      name: "idx_practice_daily_tasks_service_type"
    # Copying a task to a date twice adds it once.
    add_index :practice_daily_tasks, %i[organization_id copied_from_id task_date], unique: true,
      where: "copied_from_id IS NOT NULL", name: "idx_practice_daily_tasks_copy_once"
    add_index :practice_daily_tasks, %i[created_by_id organization_id], where: "created_by_id IS NOT NULL",
      name: "idx_practice_daily_tasks_creator"
    add_index :practice_daily_tasks, %i[completed_by_id organization_id], where: "completed_by_id IS NOT NULL",
      name: "idx_practice_daily_tasks_completed_by"
    legacy_source_index(:practice_daily_tasks)
    add_tenant_foreign_key :practice_daily_tasks, :users, :assigned_to_id
    add_tenant_foreign_key :practice_daily_tasks, :users, :created_by_id
    add_tenant_foreign_key :practice_daily_tasks, :users, :completed_by_id
    add_tenant_foreign_key :practice_daily_tasks, :tax_clients, :tax_client_id
    add_tenant_foreign_key :practice_daily_tasks, :practice_service_types, :practice_service_type_id
    add_tenant_foreign_key :practice_daily_tasks, :tax_returns, :tax_return_id
    add_tenant_foreign_key :practice_daily_tasks, :practice_daily_tasks, :copied_from_id

    TABLES.each do |table|
      add_foreign_key table, :organizations, on_delete: :restrict unless foreign_key_exists?(table, :organizations)
      RlsDatabase.install_tax_policy!(connection, table)
    end
    execute PracticeOperationsGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute PracticeOperationsGuards.drop_sql(current_schema)
    TABLES.reverse_each { |table| drop_table table }
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(", ")
  end

  def legacy_source_check(table_definition, table)
    table_definition.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id)) BETWEEN 1 AND 200",
      name: "#{table}_legacy_source_id_check"
  end

  def legacy_source_index(table)
    add_index table, %i[organization_id legacy_source_id], unique: true, where: "legacy_source_id IS NOT NULL",
      name: "idx_#{table}_legacy_source"
  end

  # Shortened so every name fits PostgreSQL's 63 characters, e.g.
  # fk_practice_client_op_assignments_template_tenant.
  def add_tenant_foreign_key(table, parent, column)
    short_table = table.to_s.sub("practice_operation_", "practice_op_").sub("practice_client_operation_", "practice_client_op_")
    short_column = column.to_s.delete_suffix("_id").sub(/\Apractice_(client_)?operation_/, "")
    add_foreign_key table, parent, column: [ column, :organization_id ], primary_key: %i[id organization_id],
      name: "fk_#{short_table}_#{short_column}_tenant", on_delete: :restrict
  end
end
