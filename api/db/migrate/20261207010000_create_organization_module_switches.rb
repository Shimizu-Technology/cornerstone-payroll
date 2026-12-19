# frozen_string_literal: true

class CreateOrganizationModuleSwitches < ActiveRecord::Migration[8.1]
  TABLE = "organization_module_switches"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :organization_module_switches do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :key, null: false
      t.datetime :turned_on_at, null: false
      t.references :turned_on_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: true
      t.datetime :turned_off_at
      t.references :turned_off_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: true
      t.text :off_reason
      t.jsonb :checks, null: false, default: {}
      t.timestamps null: false

      t.check_constraint "key IN ('org.firm_ops.enabled', 'org.tax_staff_shared_login')",
        name: "organization_module_switches_key_check"
      t.check_constraint "jsonb_typeof(checks) = 'object'",
        name: "organization_module_switches_checks_object"
      t.check_constraint <<~SQL.squish, name: "organization_module_switches_close_fields"
        (turned_off_at IS NULL AND turned_off_by_id IS NULL AND off_reason IS NULL)
        OR (turned_off_at IS NOT NULL AND turned_off_at >= turned_on_at
          AND off_reason IS NOT NULL AND char_length(btrim(off_reason)) BETWEEN 1 AND 500)
      SQL
    end

    add_index :organization_module_switches, %i[organization_id key],
      unique: true,
      where: "(turned_off_at IS NULL)",
      name: "idx_organization_module_switches_open"
    add_index :organization_module_switches, %i[organization_id key turned_on_at],
      name: "idx_organization_module_switches_history"

    install_rls_policy
    backfill_tax_staff_shared_login_switches
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table :organization_module_switches
  end

  private

  # The same policy RlsDatabase.install! creates for organization-scoped tables.
  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false, NULL, true)"
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")
    return unless rls_enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end

  # Idempotently backfill an open org.tax_staff_shared_login switch row for every
  # existing organization that already has tax_staff_shared_login_enabled = true.
  def backfill_tax_staff_shared_login_switches
    TenantScope.as_system(reason: "Backfill organization_module_switches for org.tax_staff_shared_login") do
      execute <<~SQL.squish
        INSERT INTO organization_module_switches (organization_id, key, turned_on_at, checks, created_at, updated_at)
        SELECT o.id, 'org.tax_staff_shared_login', NOW(), '{"backfilled":true}'::jsonb, NOW(), NOW()
        FROM organizations o
        WHERE o.tax_staff_shared_login_enabled = TRUE
          AND NOT EXISTS (
            SELECT 1
            FROM organization_module_switches oms
            WHERE oms.organization_id = o.id
              AND oms.key = 'org.tax_staff_shared_login'
              AND oms.turned_off_at IS NULL
          )
        ON CONFLICT (organization_id, key) WHERE (turned_off_at IS NULL) DO NOTHING
      SQL
    end
  end
end
