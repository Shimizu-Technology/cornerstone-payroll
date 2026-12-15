# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# Configurable kiosk pairing and renewal duration (p1.17, Leon's Dec 11 Option (a)
# decision). Allowed values are 30, 90 (default), 180 (6 months), and 365 (1 year)
# days — strictly no infinite / non-expiring option. Zero new tables; RLS table
# count remains unchanged.
class AddPairingDurationDaysToTimekeepingKioskSettings < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_kiosk_settings
  CONSTRAINT = :tk_kiosk_settings_pairing_duration_days_check

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column TABLE, :pairing_duration_days, :integer, null: false, default: 90
    add_check_constraint TABLE, "pairing_duration_days IN (30, 90, 180, 365)", name: CONSTRAINT
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    remove_check_constraint TABLE, name: CONSTRAINT
    remove_column TABLE, :pairing_duration_days
  end
end
