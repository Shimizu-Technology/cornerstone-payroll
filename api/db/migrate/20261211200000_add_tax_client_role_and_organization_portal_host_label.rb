# frozen_string_literal: true

require_relative "support/tax_practice_access_guards"

# Phase 3 slice p3.01 (#982):
#
# - organizations.portal_host_label: nullable lowercase DNS label (1-63 chars,
#   no xn-- punycode) with case-insensitive partial unique index.
# - Expands users_company_required_unless_tax_only so standalone tax_client
#   (role 10) logins may also exist without a Payroll company_id.
# - Refreshes tax_staff_grant_lookup so time_supervisor (9) and tax_client (10)
#   are also refused at the database lookup layer.
#
# Additive, reversible, and adds zero RLS tables (EXPECT_RLS=251, Tax=22,
# Website=0, ISO_FUNCS=5 unchanged).
class AddTaxClientRoleAndOrganizationPortalHostLabel < ActiveRecord::Migration[8.1]
  TAX_ONLY_ROLE = 8
  TAX_CLIENT_ROLE = 10
  PORTAL_HOST_LABEL_INDEX = "index_organizations_on_lower_portal_host_label"
  PORTAL_HOST_LABEL_CHECK = "organizations_portal_host_label_check"
  USERS_COMPANY_CHECK = "users_company_required_unless_tax_only"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :organizations, :portal_host_label, :string
    add_index :organizations, "lower(portal_host_label)",
      unique: true,
      where: "portal_host_label IS NOT NULL",
      name: PORTAL_HOST_LABEL_INDEX
    add_check_constraint :organizations,
      "portal_host_label IS NULL OR (portal_host_label ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' AND left(portal_host_label, 4) <> 'xn--')",
      name: PORTAL_HOST_LABEL_CHECK,
      validate: false
    validate_check_constraint :organizations, name: PORTAL_HOST_LABEL_CHECK

    remove_check_constraint :users, name: USERS_COMPANY_CHECK
    add_check_constraint :users,
      "company_id IS NOT NULL OR role IN (#{TAX_ONLY_ROLE}, #{TAX_CLIENT_ROLE})",
      name: USERS_COMPANY_CHECK,
      validate: false
    validate_check_constraint :users, name: USERS_COMPANY_CHECK

    execute TaxPracticeAccessGuards.grant_lookup_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    execute TaxPracticeAccessGuards.grant_lookup_sql(
      current_schema,
      ineligible_role_values: TaxPracticeAccessGuards::PREVIOUS_INELIGIBLE_ROLE_VALUES
    )

    if select_value("SELECT EXISTS (SELECT 1 FROM users WHERE company_id IS NULL AND role = #{TAX_CLIENT_ROLE})")
      raise ActiveRecord::IrreversibleMigration,
        "Standalone tax_client logins have no company; remove or assign them before rolling back"
    end

    remove_check_constraint :users, name: USERS_COMPANY_CHECK
    add_check_constraint :users,
      "company_id IS NOT NULL OR role = #{TAX_ONLY_ROLE}",
      name: USERS_COMPANY_CHECK,
      validate: false
    validate_check_constraint :users, name: USERS_COMPANY_CHECK

    remove_check_constraint :organizations, name: PORTAL_HOST_LABEL_CHECK
    remove_index :organizations, name: PORTAL_HOST_LABEL_INDEX
    remove_column :organizations, :portal_host_label
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end
end
