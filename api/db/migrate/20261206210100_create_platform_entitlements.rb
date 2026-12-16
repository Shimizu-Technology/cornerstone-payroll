# frozen_string_literal: true

class CreatePlatformEntitlements < ActiveRecord::Migration[8.1]
  ORGANIZATION_TABLE = "organization_entitlements"
  COMPANY_TABLE = "company_entitlements"

  def up
    create_table :organization_entitlements do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.date :effective_on, null: false
      t.date :ends_on
      t.datetime :superseded_at
      t.integer :version, null: false
      t.integer :lock_version, null: false, default: 0
      t.string :enforcement_mode, null: false, default: "advisory"
      t.jsonb :enabled_module_keys, null: false, default: []
      t.jsonb :limits, null: false, default: {}
      t.date :seasonal_seats_active_until
      t.references :changed_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :reason, null: false, limit: 500
      t.timestamps null: false

      t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "organization_entitlements_ends_on_check"
      t.check_constraint "version > 0", name: "organization_entitlements_version_check"
      t.check_constraint "enforcement_mode IN ('advisory', 'enforced')", name: "organization_entitlements_enforcement_mode_check"
      t.check_constraint "jsonb_typeof(enabled_module_keys) = 'array'", name: "organization_entitlements_module_keys_array"
      t.check_constraint "jsonb_typeof(limits) = 'object'", name: "organization_entitlements_limits_object"
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 500", name: "organization_entitlements_reason_check"
    end

    add_index :organization_entitlements, :organization_id, unique: true, where: "(superseded_at IS NULL)",
      name: "idx_organization_entitlements_one_current"
    add_index :organization_entitlements, %i[organization_id version], unique: true,
      name: "idx_organization_entitlements_org_version"

    create_table :company_entitlements do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.date :effective_on, null: false
      t.date :ends_on
      t.datetime :superseded_at
      t.integer :version, null: false
      t.integer :lock_version, null: false, default: 0
      t.string :plan_key, null: false
      t.jsonb :addon_module_keys, null: false, default: []
      t.string :payer_type, null: false, default: "firm"
      t.string :enforcement_mode, null: false, default: "advisory"
      t.jsonb :limits, null: false, default: {}
      t.references :changed_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :reason, null: false, limit: 500
      t.timestamps null: false

      t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "company_entitlements_ends_on_check"
      t.check_constraint "version > 0", name: "company_entitlements_version_check"
      t.check_constraint "plan_key IN ('base', 'portals_hr', 'workforce_suite')", name: "company_entitlements_plan_key_check"
      t.check_constraint "payer_type IN ('firm', 'client')", name: "company_entitlements_payer_type_check"
      t.check_constraint "enforcement_mode IN ('advisory', 'enforced')", name: "company_entitlements_enforcement_mode_check"
      t.check_constraint "jsonb_typeof(addon_module_keys) = 'array'", name: "company_entitlements_addon_keys_array"
      t.check_constraint "jsonb_typeof(limits) = 'object'", name: "company_entitlements_limits_object"
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 500", name: "company_entitlements_reason_check"
    end

    add_index :company_entitlements, :company_id, unique: true, where: "(superseded_at IS NULL)",
      name: "idx_company_entitlements_one_current"
    add_index :company_entitlements, %i[company_id version], unique: true,
      name: "idx_company_entitlements_company_version"

    install_rls_policies
  end

  def down
    drop_table :company_entitlements
    drop_table :organization_entitlements
  end

  private

  # The same policies RlsDatabase.install! creates: organization_entitlements
  # is organization-scoped, company_entitlements company-scoped.
  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{ORGANIZATION_TABLE}', NULL, NULL, false, NULL, true)"
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{COMPANY_TABLE}', NULL, NULL, false, NULL, false)"
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")
    return unless rls_enforced

    [ ORGANIZATION_TABLE, COMPANY_TABLE ].each do |table|
      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
