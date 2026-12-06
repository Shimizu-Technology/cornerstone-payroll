# frozen_string_literal: true

class AddProvenanceToClientOperatingProfiles < ActiveRecord::Migration[8.1]
  OVERRIDE_KEYS_CHECK = :client_operating_profiles_explicit_override_keys_array_check

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    # Every existing version stays pinned to its pre-platform resolution.
    add_column :client_operating_profiles, :legacy_pinned, :boolean, null: false, default: true
    add_column :client_operating_profiles, :explicit_override_keys, :jsonb, null: false, default: []
    add_check_constraint :client_operating_profiles, "jsonb_typeof(explicit_override_keys) = 'array'",
      name: OVERRIDE_KEYS_CHECK
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE client_operating_profiles IN ACCESS EXCLUSIVE MODE"

    has_provenance = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1
        FROM client_operating_profiles
        WHERE legacy_pinned = false OR explicit_override_keys <> '[]'::jsonb
      )
    SQL

    if has_provenance
      raise ActiveRecord::IrreversibleMigration,
        "Operating profiles inherit organization defaults or record explicit overrides; rolling back would discard that provenance."
    end

    remove_check_constraint :client_operating_profiles, name: OVERRIDE_KEYS_CHECK
    remove_column :client_operating_profiles, :explicit_override_keys
    remove_column :client_operating_profiles, :legacy_pinned
  end
end
