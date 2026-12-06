# frozen_string_literal: true

require_relative "support/company_organization_move_guard"

# Issue #950 (follow-up to #949, WISP addendum G-8):
# Installs `companies_organization_move_guard`, which refuses any change to
# `companies.organization_id` unless `current_user` holds the `companies` owner
# role. Migrations and the SECURITY DEFINER `rehome_company_audit_logs(...)`
# still move companies; `payroll_app` direct UPDATEs are refused with 42501.
#
# Lock profile: no table rewrite and no row reads. CREATE OR REPLACE TRIGGER
# takes SHARE ROW EXCLUSIVE on `companies` (DROP TRIGGER on down takes ACCESS
# EXCLUSIVE briefly), bounded by SET LOCAL lock_timeout = '5s'.
class BlockCompanyOrganizationMovesOutsideRehome < ActiveRecord::Migration[8.1]
  def up
    TenantScope.as_system(reason: "Install the companies.organization_id move guard") do
      execute "SET LOCAL lock_timeout = '5s'"
      execute CompanyOrganizationMoveGuard.schema_sql
    end
  end

  def down
    TenantScope.as_system(reason: "Remove the companies.organization_id move guard") do
      execute "SET LOCAL lock_timeout = '5s'"
      execute CompanyOrganizationMoveGuard.drop_sql(select_value("SELECT current_schema()"))
    end
  end
end
