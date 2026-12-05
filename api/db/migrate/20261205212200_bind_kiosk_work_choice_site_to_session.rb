# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# A kiosk work choice must name the site its kiosk session is bound to. The
# composite key skips phone rows, whose kiosk_session_id is NULL (MATCH SIMPLE).
class BindKioskWorkChoiceSiteToSession < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_index :timekeeping_kiosk_sessions,
      %i[id company_id kiosk_device_id clock_subject_id site_id],
      unique: true,
      name: :idx_tk_kiosk_sessions_site_identity_key
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_kiosk_sessions,
      column: %i[kiosk_session_id company_id kiosk_device_id clock_subject_id site_id],
      primary_key: %i[id company_id kiosk_device_id clock_subject_id site_id],
      name: :fk_tk_work_choice_records_kiosk_session_site, on_delete: :restrict
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)

    remove_foreign_key :timekeeping_work_choice_records, name: :fk_tk_work_choice_records_kiosk_session_site
    remove_index :timekeeping_kiosk_sessions, name: :idx_tk_kiosk_sessions_site_identity_key
  end
end
