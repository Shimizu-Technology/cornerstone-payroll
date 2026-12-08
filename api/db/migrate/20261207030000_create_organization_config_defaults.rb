# frozen_string_literal: true

class CreateOrganizationConfigDefaults < ActiveRecord::Migration[8.1]
  TABLE = "organization_config_defaults"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :organization_config_defaults do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.date :effective_on, null: false
      t.date :ends_on
      t.datetime :superseded_at
      t.integer :version, null: false
      t.integer :lock_version, null: false, default: 0
      t.jsonb :options, null: false, default: {}
      t.references :changed_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :reason, null: false, limit: 500
      t.timestamps null: false

      t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "organization_config_defaults_ends_on_check"
      t.check_constraint "version > 0", name: "organization_config_defaults_version_check"
      t.check_constraint "jsonb_typeof(options) = 'object'", name: "organization_config_defaults_options_object"
      t.check_constraint "char_length(btrim(reason)) BETWEEN 1 AND 500", name: "organization_config_defaults_reason_check"
    end

    add_index :organization_config_defaults, %i[organization_id version], unique: true,
      name: "idx_organization_config_defaults_org_version"
    add_index :organization_config_defaults, %i[organization_id effective_on],
      name: "idx_organization_config_defaults_timeline"
    # At most one non-superseded default covers any date (btree_gist is
    # already enabled for the employee timelines).
    execute <<~SQL.squish
      ALTER TABLE organization_config_defaults
      ADD CONSTRAINT organization_config_defaults_no_overlap
      EXCLUDE USING gist (organization_id WITH =, daterange(effective_on, ends_on, '[]') WITH &&)
      WHERE (superseded_at IS NULL)
    SQL

    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table :organization_config_defaults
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
end
