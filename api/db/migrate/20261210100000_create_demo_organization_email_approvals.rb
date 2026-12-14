# frozen_string_literal: true

require_relative "support/demo_organization_email_approval_function"

# Per-demo-organization approved email list. Staff-admin-typed invites for an
# immutable demo organization (organizations.demo = true) auto-approve the
# address for that demo organization so Clerk invitations, invite emails,
# sign-in binding, and outbound demo checks succeed without adding the address
# to the server-wide DEMO_EMAIL_ALLOWLIST. Untyped automatic outbound remains
# blocked.
class CreateDemoOrganizationEmailApprovals < ActiveRecord::Migration[8.1]
  TABLE = "demo_organization_email_approvals"
  SOURCES = %w[admin_added org_admin_invite staff_invite tax_staff_invite].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.bigint :organization_id, null: false
      t.string :email, null: false
      t.string :source, null: false
      t.bigint :created_by_id
      t.timestamps null: false

      t.index %i[organization_id email], unique: true, name: :idx_demo_org_email_approvals_org_email
      t.index :created_by_id, where: "created_by_id IS NOT NULL", name: :idx_demo_org_email_approvals_created_by
      t.check_constraint "email = lower(btrim(email)) AND char_length(email) BETWEEN 3 AND 254 AND position('@' in email) > 1",
        name: :demo_org_email_approvals_email_check
      t.check_constraint "source IN (#{SOURCES.map { |source| "'#{source}'" }.join(', ')})",
        name: :demo_org_email_approvals_source_check
    end
    add_foreign_key TABLE, :organizations, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :created_by_id, on_delete: :nullify

    install_rls_policy
    execute DemoOrganizationEmailApprovalFunction.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "DROP FUNCTION IF EXISTS #{DemoOrganizationEmailApprovalFunction.qualified_signature(current_schema)}"
    drop_table TABLE
  end

  private

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false, NULL, true)"
    rls_enforced = select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    return unless rls_enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end

  def current_schema
    select_value("SELECT current_schema()")
  end
end
