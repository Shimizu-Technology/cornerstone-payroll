# frozen_string_literal: true

class CreatePayPeriodChecklistTables < ActiveRecord::Migration[8.1]
  ORGANIZATION_TABLE = "organization_fulfillment_step_defaults"
  COMPANY_TABLES = %w[company_checklist_item_overrides pay_period_custom_checklist_items].freeze
  SIGNALS_SQL = "('none', 'eftps_recorded', 'guam_withholding_recorded')"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    # One row per organization: core step defaults plus firm custom item
    # templates. No user references live inside the JSON.
    create_table :organization_fulfillment_step_defaults do |t|
      t.references :organization, null: false, index: { unique: true, name: "idx_organization_fulfillment_step_defaults_org" },
        foreign_key: { on_delete: :restrict }
      t.jsonb :core_step_defaults, null: false, default: {}
      t.jsonb :custom_item_templates, null: false, default: []
      t.references :updated_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.timestamps null: false

      t.check_constraint "jsonb_typeof(core_step_defaults) = 'object'",
        name: "organization_fulfillment_step_defaults_core_object"
      t.check_constraint "jsonb_typeof(custom_item_templates) = 'array'",
        name: "organization_fulfillment_step_defaults_templates_array"
    end

    create_table :company_checklist_item_overrides do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.string :item_key, null: false
      t.string :source, null: false
      t.string :label
      t.string :category
      t.boolean :enabled, null: false, default: true
      t.string :auto_check_signal
      t.boolean :proof_required
      t.integer :due_offset_days_from_payday
      t.references :default_assignee, foreign_key: { to_table: :users, on_delete: :nullify }
      t.integer :position, null: false, default: 0
      t.references :updated_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.timestamps null: false

      t.check_constraint "source IN ('firm_override', 'company_custom')",
        name: "company_checklist_item_overrides_source_check"
      t.check_constraint "item_key ~ '^[a-z][a-z0-9_]{0,63}$'",
        name: "company_checklist_item_overrides_item_key_check"
      t.check_constraint "auto_check_signal IS NULL OR auto_check_signal IN #{SIGNALS_SQL}",
        name: "company_checklist_item_overrides_signal_check"
      t.check_constraint "due_offset_days_from_payday IS NULL OR due_offset_days_from_payday BETWEEN -7 AND 14",
        name: "company_checklist_item_overrides_due_offset_check"
      t.check_constraint "source <> 'company_custom' OR (label IS NOT NULL AND category IS NOT NULL)",
        name: "company_checklist_item_overrides_custom_fields_check"
      # Company items live in their own key namespace, so a firm template
      # added later can never share a key with one.
      t.check_constraint "(source = 'company_custom') = (item_key LIKE 'company\\_%')",
        name: "company_checklist_item_overrides_key_namespace_check"
    end

    add_index :company_checklist_item_overrides, %i[company_id item_key], unique: true,
      name: "idx_company_checklist_item_overrides_key"

    create_table :pay_period_custom_checklist_items do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }
      t.references :pay_period, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :item_key, null: false
      t.string :label, null: false
      t.string :category, null: false
      t.string :auto_check_signal, null: false, default: "none"
      t.references :assignee, foreign_key: { to_table: :users, on_delete: :nullify }
      t.date :due_on
      t.boolean :proof_required, null: false, default: false
      t.string :status, null: false, default: "pending"
      t.datetime :completed_at
      t.references :completed_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :completed_by_name
      t.text :proof_notes
      t.integer :position, null: false, default: 0
      t.timestamps null: false

      t.check_constraint "status IN ('pending', 'completed', 'cancelled')",
        name: "pay_period_custom_checklist_items_status_check"
      t.check_constraint "auto_check_signal IN #{SIGNALS_SQL}",
        name: "pay_period_custom_checklist_items_signal_check"
      t.check_constraint "status = 'completed' OR (completed_at IS NULL AND completed_by_id IS NULL AND completed_by_name IS NULL)",
        name: "pay_period_custom_checklist_items_completion_check"
      t.check_constraint "status <> 'completed' OR (completed_at IS NOT NULL AND completed_by_name IS NOT NULL)",
        name: "pay_period_custom_checklist_items_completed_fields_check"
    end

    add_index :pay_period_custom_checklist_items, %i[pay_period_id item_key], unique: true,
      name: "idx_pay_period_custom_checklist_items_key"

    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table :pay_period_custom_checklist_items
    drop_table :company_checklist_item_overrides
    drop_table :organization_fulfillment_step_defaults
  end

  private

  # The same policies RlsDatabase.install! creates: the defaults table is
  # organization-scoped, the other two company-scoped.
  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{ORGANIZATION_TABLE}', NULL, NULL, false, NULL, true)"
    COMPANY_TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false, NULL, false)"
    end
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")
    return unless rls_enforced

    [ ORGANIZATION_TABLE, *COMPANY_TABLES ].each do |table|
      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
