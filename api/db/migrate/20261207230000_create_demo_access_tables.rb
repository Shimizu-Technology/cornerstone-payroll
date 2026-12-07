# frozen_string_literal: true

require_relative "support/demo_email_approval_function"

# Settings → Demo access. Each demo company keeps its own list of approved
# demo addresses and its own "Only allow listed addresses" switch. Both are
# keyed by company_id alone, so they move with the company when
# OrganizationCompanyTransfer gives it a new organization. Additive only; the
# DEMO_EMAIL_ALLOWLIST environment list still applies to every demo.
class CreateDemoAccessTables < ActiveRecord::Migration[8.1]
  SOURCES = %w[admin_added client_invite supervisor_invite].freeze
  TABLES = %w[demo_email_approvals demo_access_settings].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :demo_email_approvals do |t|
      t.bigint :company_id, null: false
      t.string :email, null: false
      t.string :source, null: false
      t.bigint :created_by_id
      t.timestamps null: false

      t.index %i[company_id email], unique: true, name: :idx_demo_email_approvals_company_email
      t.index :created_by_id, where: "created_by_id IS NOT NULL", name: :idx_demo_email_approvals_created_by
      # Stored as the comparison key DemoOutbound.normalize makes.
      t.check_constraint "email = lower(btrim(email)) AND char_length(email) BETWEEN 3 AND 254 AND position('@' in email) > 1",
        name: :demo_email_approvals_email_check
      t.check_constraint "source IN (#{SOURCES.map { |source| "'#{source}'" }.join(', ')})",
        name: :demo_email_approvals_source_check
    end
    add_foreign_key :demo_email_approvals, :companies, on_delete: :restrict
    add_foreign_key :demo_email_approvals, :users, column: :created_by_id, on_delete: :nullify

    create_table :demo_access_settings do |t|
      t.bigint :company_id, null: false
      t.boolean :only_listed_addresses, null: false, default: false
      t.bigint :updated_by_id
      t.timestamps null: false

      t.index :company_id, unique: true, name: :idx_demo_access_settings_company
      t.index :updated_by_id, where: "updated_by_id IS NOT NULL", name: :idx_demo_access_settings_updated_by
    end
    add_foreign_key :demo_access_settings, :companies, on_delete: :restrict
    add_foreign_key :demo_access_settings, :users, column: :updated_by_id, on_delete: :nullify

    TABLES.each { |table| install_rls_policy(table) }
    execute DemoEmailApprovalFunction.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "DROP FUNCTION IF EXISTS #{DemoEmailApprovalFunction.qualified_signature(current_schema)}"
    drop_table :demo_access_settings
    drop_table :demo_email_approvals
  end

  private

  def install_rls_policy(table)
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
  end

  def current_schema
    select_value("SELECT current_schema()")
  end
end
