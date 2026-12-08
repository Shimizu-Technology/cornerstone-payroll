# frozen_string_literal: true

# A worker whose phone clock-in was refused by the site location rules
# (p3.03, #876) records the time they actually worked through manual recovery
# with its own source, so reviewers can see why the punch is missing.
class AddLocationBlockedRecoverySource < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_recovery_events
  CONSTRAINT = :timekeeping_recovery_events_source_check

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    remove_check_constraint TABLE, name: CONSTRAINT
    add_check_constraint TABLE,
      "recovery_source IN ('outage', 'missed_punch', 'device_offline', 'location_blocked')",
      name: CONSTRAINT
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    # Recovery events are append-only evidence, so a recorded location_blocked
    # recovery can be neither deleted nor narrowed away.
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE recovery_source = 'location_blocked')")
      raise ActiveRecord::IrreversibleMigration,
        "A location_blocked recovery is recorded; it is retained evidence and the source cannot be removed"
    end

    remove_check_constraint TABLE, name: CONSTRAINT
    add_check_constraint TABLE,
      "recovery_source IN ('outage', 'missed_punch', 'device_offline')",
      name: CONSTRAINT
  end
end
