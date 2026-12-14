# frozen_string_literal: true

# Site location rules for phone punches (p3.03, #876). Each site can carry a
# pin and an allowed radius, and each company has one location policy for
# phone clock-ins. A company without a policy row is "off", so nothing changes
# for any company until an administrator turns the rules on.
class AddSiteLocationRules < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_location_policies

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :timekeeping_sites, :latitude, :decimal, precision: 9, scale: 6
    add_column :timekeeping_sites, :longitude, :decimal, precision: 9, scale: 6
    add_column :timekeeping_sites, :geofence_radius_meters, :integer
    add_column :timekeeping_sites, :location_label, :string
    add_column :timekeeping_sites, :location_set_at, :datetime
    add_column :timekeeping_sites, :location_set_by_user_id, :bigint
    add_foreign_key :timekeeping_sites, :users, column: :location_set_by_user_id, on_delete: :restrict
    add_index :timekeeping_sites, :location_set_by_user_id, where: "location_set_by_user_id IS NOT NULL",
      name: :idx_timekeeping_sites_location_set_by
    # A pin is all or nothing: coordinates, radius and who set it together.
    add_check_constraint :timekeeping_sites, <<~SQL.squish, name: :timekeeping_sites_location_check
      (latitude IS NULL AND longitude IS NULL AND geofence_radius_meters IS NULL AND location_label IS NULL
        AND location_set_at IS NULL AND location_set_by_user_id IS NULL)
      OR (latitude IS NOT NULL AND longitude IS NOT NULL AND geofence_radius_meters IS NOT NULL
        AND location_set_at IS NOT NULL AND location_set_by_user_id IS NOT NULL
        AND latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180
        AND geofence_radius_meters BETWEEN 25 AND 3000
        AND (location_label IS NULL OR char_length(btrim(location_label::text)) BETWEEN 1 AND 255))
    SQL

    create_table TABLE do |t|
      t.bigint :company_id, null: false
      t.string :enforcement, null: false, default: "off"
      t.string :unavailable_action, null: false, default: "block"
      t.bigint :updated_by_user_id, null: false
      t.timestamps

      t.index :company_id, unique: true, name: :idx_timekeeping_location_policies_company
      t.index :updated_by_user_id, name: :idx_timekeeping_location_policies_updated_by

      t.check_constraint "enforcement IN ('off', 'flag', 'require')", name: :timekeeping_location_policies_enforcement_check
      t.check_constraint "unavailable_action IN ('block', 'flag')", name: :timekeeping_location_policies_unavailable_check
    end

    add_foreign_key TABLE, :companies, on_delete: :restrict
    add_foreign_key TABLE, :users, column: :updated_by_user_id, on_delete: :restrict

    install_rls_policy
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    # Dropping the table drops its check constraints, foreign keys and RLS
    # policy with it. Punch evidence already recorded stays in punch metadata.
    drop_table TABLE

    remove_check_constraint :timekeeping_sites, name: :timekeeping_sites_location_check
    remove_index :timekeeping_sites, name: :idx_timekeeping_sites_location_set_by
    remove_foreign_key :timekeeping_sites, column: :location_set_by_user_id
    remove_column :timekeeping_sites, :location_set_by_user_id
    remove_column :timekeeping_sites, :location_set_at
    remove_column :timekeeping_sites, :location_label
    remove_column :timekeeping_sites, :geofence_radius_meters
    remove_column :timekeeping_sites, :longitude
    remove_column :timekeeping_sites, :latitude
  end

  private

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless enforced

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end
end
