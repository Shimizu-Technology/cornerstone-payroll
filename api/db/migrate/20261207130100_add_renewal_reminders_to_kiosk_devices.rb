# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# Renewal reminders (p1.08 B4a, spec 8.1 M6). The hourly reminder job emails
# each paired tablet's kiosk admins once at 7 days and once at 1 day before
# the pairing ends, and records each send here; renew clears both.
class AddRenewalRemindersToKioskDevices < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_kiosk_devices

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column TABLE, :renewal_7d_reminded_at, :datetime
    add_column TABLE, :renewal_1d_reminded_at, :datetime
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    remove_column TABLE, :renewal_1d_reminded_at
    remove_column TABLE, :renewal_7d_reminded_at
  end
end
