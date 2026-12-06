# frozen_string_literal: true

class CreateTaxStaffAccessGrants < ActiveRecord::Migration[8.1]
  TABLE = "tax_staff_access_grants"

  def up
    add_column :organizations, :tax_staff_shared_login_enabled, :boolean, null: false, default: false

    add_index :users, %i[id organization_id], unique: true, name: "idx_users_id_organization_id"

    create_table :tax_staff_access_grants do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :restrict }
      t.references :user, null: false, foreign_key: { on_delete: :restrict }
      t.string :tax_role, null: false
      t.bigint :tax_user_id
      t.string :status, null: false, default: "active"
      t.references :granted_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.datetime :granted_at, null: false
      t.references :revoked_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.datetime :revoked_at
      t.string :revocation_reason, limit: 500
      t.jsonb :metadata, null: false, default: {}
      t.timestamps null: false

      t.check_constraint "tax_role IN ('admin', 'employee')", name: "tax_staff_access_grants_tax_role_check"
      t.check_constraint "status IN ('active', 'revoked')", name: "tax_staff_access_grants_status_check"
      t.check_constraint(
        "(status = 'active' AND revoked_at IS NULL AND revoked_by_id IS NULL) OR (status = 'revoked' AND revoked_at IS NOT NULL)",
        name: "tax_staff_access_grants_revoked_at_consistency"
      )
    end

    add_index :tax_staff_access_grants, %i[organization_id user_id],
      unique: true,
      where: "status = 'active'",
      name: "idx_tax_staff_access_grants_one_active_per_user"
    add_index :tax_staff_access_grants, %i[organization_id status],
      name: "idx_tax_staff_access_grants_org_status"
    add_index :tax_staff_access_grants, %i[user_id status],
      name: "idx_tax_staff_access_grants_user_status"
    add_index :tax_staff_access_grants, :tax_user_id,
      where: "tax_user_id IS NOT NULL",
      name: "idx_tax_staff_access_grants_tax_user_id"
    add_index :tax_staff_access_grants, :tax_user_id,
      unique: true,
      where: "status = 'active' AND tax_user_id IS NOT NULL",
      name: "idx_tax_staff_access_grants_one_active_per_tax_user"

    execute <<~SQL.squish
      ALTER TABLE #{TABLE}
      ADD CONSTRAINT fk_tax_staff_access_grants_user_organization
      FOREIGN KEY (user_id, organization_id)
      REFERENCES users (id, organization_id)
      ON DELETE RESTRICT
    SQL

    install_rls_policy
  end

  def down
    drop_table :tax_staff_access_grants
    remove_index :users, name: "idx_users_id_organization_id"
    remove_column :organizations, :tax_staff_shared_login_enabled
  end

  private

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false, NULL, true)"
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")
    return unless rls_enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
