# frozen_string_literal: true

require_relative "support/tax_practice_access_guards"

# Phase 2 build-ahead (#970):
#
# - organizations.demo, set only at creation; a trigger refuses any later change.
# - organization_compliance_clearances: platform-admin counsel clearance
#   records. At most one active clearance per organization and kind. It is a
#   Payroll organization table (RLS_PROTECTED_TABLES + RLS_ORG_PROTECTED_TABLES),
#   so the module switch readiness checks read it under TenantScope.as_system.
# - users.company_id may be null only for a tax_only login (role 8).
# - The three Tax Practice operational switch keys.
# - tax_staff_grant_lookup(user_id, organization_id).
class AddDemoOrganizationsCounselClearanceAndTaxStaffAccess < ActiveRecord::Migration[8.1]
  CLEARANCES = "organization_compliance_clearances"
  TAX_ONLY_ROLE = 8
  SWITCH_KEYS = %w[
    org.firm_ops.enabled org.tax_staff_shared_login
    org.tax_practice.workspace org.tax_practice.client_portal org.tax_practice.public_intake
  ].freeze
  PREVIOUS_SWITCH_KEYS = %w[org.firm_ops.enabled org.tax_staff_shared_login].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :organizations, :demo, :boolean, null: false, default: false

    create_table CLEARANCES do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :kind, null: false
      t.references :granted_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamptz :granted_at, null: false
      t.timestamptz :revoked_at
      t.references :revoked_by, foreign_key: { to_table: :users, on_delete: :restrict }
      t.text :reason, null: false
      t.text :revoke_reason
      t.text :reference_note
      t.timestamps null: false

      t.check_constraint "kind IN ('tax_practice_counsel')", name: "organization_compliance_clearances_kind_check"
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 2000",
        name: "organization_compliance_clearances_reason_check"
      t.check_constraint <<~SQL.squish, name: "organization_compliance_clearances_revoke_fields"
        (revoked_at IS NULL AND revoked_by_id IS NULL AND revoke_reason IS NULL)
        OR (revoked_at IS NOT NULL AND revoked_at >= granted_at AND revoked_by_id IS NOT NULL
          AND revoke_reason IS NOT NULL AND char_length(btrim(revoke_reason)) BETWEEN 1 AND 2000)
      SQL
    end

    add_index CLEARANCES, %i[organization_id kind], unique: true, where: "revoked_at IS NULL",
      name: "idx_organization_compliance_clearances_one_active"
    add_index CLEARANCES, %i[organization_id kind granted_at], name: "idx_organization_compliance_clearances_history"
    install_clearance_rls_policy

    change_column_null :users, :company_id, true
    add_check_constraint :users, "company_id IS NOT NULL OR role = #{TAX_ONLY_ROLE}",
      name: "users_company_required_unless_tax_only"

    replace_switch_key_check(SWITCH_KEYS)

    execute TaxPracticeAccessGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxPracticeAccessGuards.drop_sql(current_schema)

    replace_switch_key_check(PREVIOUS_SWITCH_KEYS)

    if select_value("SELECT EXISTS (SELECT 1 FROM users WHERE company_id IS NULL)")
      raise ActiveRecord::IrreversibleMigration, "Standalone tax_only logins have no company; assign one before rolling back"
    end
    remove_check_constraint :users, name: "users_company_required_unless_tax_only"
    change_column_null :users, :company_id, false

    drop_table CLEARANCES
    remove_column :organizations, :demo
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end

  def replace_switch_key_check(keys)
    remove_check_constraint :organization_module_switches, name: "organization_module_switches_key_check"
    add_check_constraint :organization_module_switches, "key IN (#{keys.map { |key| connection.quote(key) }.join(', ')})",
      name: "organization_module_switches_key_check"
  end

  # The same policy RlsDatabase.install! creates for organization-scoped tables.
  def install_clearance_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{CLEARANCES}', NULL, NULL, false, NULL, true)"
    rls_enforced = select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")
    return unless rls_enforced

    execute "ALTER TABLE #{CLEARANCES} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{CLEARANCES} FORCE ROW LEVEL SECURITY"
  end
end
