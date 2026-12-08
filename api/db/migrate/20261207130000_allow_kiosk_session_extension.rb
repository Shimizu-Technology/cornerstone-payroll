# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# Session extension (p1.08 B4a, spec 8.1 M5). An active session's expiry may
# move forward, up to 15 minutes from its start; the trigger never reads the
# wall clock, so the extend service refuses an expired session under its
# lock [R2-NB3]. Every existing session is 2 minutes long, so the new window
# check validates at once.
class AllowKioskSessionExtension < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_kiosk_sessions
  OLD_CHECK = :tk_kiosk_sessions_window_check
  NEW_CHECK = :tk_kiosk_sessions_expiry_window_check

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute TimekeepingKioskGuards.session_lifecycle_sql(extension: true)
    remove_check_constraint TABLE, name: OLD_CHECK
    add_check_constraint TABLE, "expires_at > started_at AND expires_at <= started_at + interval '15 minutes'",
      name: NEW_CHECK, validate: false
    validate_check_constraint TABLE, name: NEW_CHECK
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The kiosk tables force RLS; without this the guard would see no rows.
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    remove_check_constraint TABLE, name: NEW_CHECK
    add_check_constraint TABLE, "expires_at > started_at", name: OLD_CHECK
    execute TimekeepingKioskGuards.session_lifecycle_sql
  end
end
