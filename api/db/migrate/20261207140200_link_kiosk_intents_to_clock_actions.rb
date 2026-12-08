# frozen_string_literal: true

# Links a committed intent to its clock action (p1.08 B4b, spec 8.1 M8b) and
# validates the session grant check. The intents table is new and empty, so
# the key validates at once; every existing session has null grant columns,
# so the check does too. For End break and clock out the key names the
# parent break_end action.
class LinkKioskIntentsToClockActions < ActiveRecord::Migration[8.1]
  FOREIGN_KEY = :fk_tk_kiosk_intents_clock_action

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    # MATCH SIMPLE: skipped while clock_action_id is null.
    add_foreign_key :timekeeping_kiosk_action_intents, :timekeeping_clock_actions,
      column: %i[clock_action_id company_id], primary_key: %i[id company_id],
      name: FOREIGN_KEY, on_delete: :restrict
    validate_check_constraint :timekeeping_kiosk_sessions, name: :tk_kiosk_sessions_commit_grant_check
  end

  # Drops a key and reads no rows. A validated check needs no undoing: M8's
  # down drops it.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_foreign_key :timekeeping_kiosk_action_intents, name: FOREIGN_KEY, if_exists: true
  end
end
