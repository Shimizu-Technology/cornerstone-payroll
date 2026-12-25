# frozen_string_literal: true

# Certified payroll CP-2.2 (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §4.4
# item 14): how one project's weekly reports translate into a contractor
# portal's upload file. One row per project and portal type, holding the
# portal's project code and contractor ID, the most rows a file may hold
# (the export splits a larger week into several files), the classification
# code map (classification id -> portal craft and classification) and the
# deduction code map (the report's "Other" deduction label -> portal code).
#
# Personal details (full SSN, address, phone, email) stay out of an export
# unless include_pii is set, which records who opted in and when
# (certified_portal_mappings_pii_check keeps the three together).
#
# Additive: one new table under the standard company RLS policy
# (EXPECT_RLS 333 -> 334 on main). Nothing writes to it unless the demo-only
# payroll.certified_payroll.portal_exports switch is open. Rolling back
# refuses while any mapping exists, so setup is never dropped silently.
class CreateCertifiedPayrollPortalMappings < ActiveRecord::Migration[8.1]
  TABLE = :certified_payroll_portal_mappings
  PORTAL_TYPES = %w[lcptracker emars custom_csv].freeze
  MAX_ROWS_PER_FILE_LIMIT = 10_000
  ROLLBACK_LOCK_ORDER = %i[companies users certified_payroll_projects certified_payroll_portal_mappings].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.bigint :project_id, null: false
      t.string :portal_type, null: false, limit: 30
      t.string :portal_project_code, limit: 100
      t.string :portal_contractor_id, limit: 100
      t.integer :max_rows_per_file, null: false, default: 200
      # { "<certified_payroll_classifications.id>" => { "portal_craft" => "...", "portal_classification" => "..." } }
      t.jsonb :classification_mappings, null: false, default: {}
      # { "<report Other deduction label>" => "<portal deduction code>" }
      t.jsonb :deduction_mappings, null: false, default: {}
      t.boolean :include_pii, null: false, default: false
      t.datetime :pii_opted_in_at
      t.bigint :pii_opted_in_by_user_id
      t.bigint :created_by_user_id, null: false
      t.bigint :updated_by_user_id, null: false
      t.integer :lock_version, null: false, default: 0
      t.timestamps null: false

      t.index %i[id company_id], unique: true, name: "idx_certified_portal_mappings_tenant_key"
      t.index %i[project_id portal_type], unique: true, name: "idx_certified_portal_mappings_project_portal"
      t.index %i[project_id company_id], name: "idx_certified_portal_mappings_project"
      t.index :company_id, name: "idx_certified_portal_mappings_company"
      t.index :pii_opted_in_by_user_id, where: "pii_opted_in_by_user_id IS NOT NULL", name: "idx_certified_portal_mappings_pii_by"
      t.index :created_by_user_id, name: "idx_certified_portal_mappings_created_by"
      t.index :updated_by_user_id, name: "idx_certified_portal_mappings_updated_by"

      t.check_constraint "portal_type IN (#{PORTAL_TYPES.map { |type| "'#{type}'" }.join(', ')})", name: "certified_portal_mappings_type_check"
      t.check_constraint "max_rows_per_file BETWEEN 1 AND #{MAX_ROWS_PER_FILE_LIMIT}", name: "certified_portal_mappings_rows_check"
      t.check_constraint "jsonb_typeof(classification_mappings) = 'object' AND jsonb_typeof(deduction_mappings) = 'object'",
        name: "certified_portal_mappings_json_check"
      t.check_constraint <<~SQL.squish, name: "certified_portal_mappings_pii_check"
        (include_pii AND pii_opted_in_at IS NOT NULL AND pii_opted_in_by_user_id IS NOT NULL)
        OR (NOT include_pii AND pii_opted_in_at IS NULL AND pii_opted_in_by_user_id IS NULL)
      SQL
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :certified_payroll_projects, column: %i[project_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_portal_mappings_project", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :pii_opted_in_by_user_id, name: "fk_certified_portal_mappings_pii_by", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :created_by_user_id, name: "fk_certified_portal_mappings_created_by", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :updated_by_user_id, name: "fk_certified_portal_mappings_updated_by", on_delete: :restrict

    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLE} IN SHARE MODE NOWAIT"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE})")
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll portal mappings exist. Switch off portal exports and roll back the application code instead."
    end

    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    drop_table TABLE
  end

  private

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
