# frozen_string_literal: true

# How a company uses the time cutoff (W-D): off, remind (notices and reminder
# emails), or lock. "lock" reminds too; holding unapproved time out of a pay
# run comes later. Off by default.
#
# Cutoff notices used to follow the timekeeping.cutoff_controls switch, which
# still gates leave and statements. Any company with that switch on keeps its
# notices: it starts at remind.
class AddTimekeepingTimeCutoffMode < ActiveRecord::Migration[8.1]
  CUTOFF_CONTROLS_KEY = "timekeeping.cutoff_controls"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"

    add_column :timekeeping_policy_settings, :time_cutoff_mode, :string, default: "off", null: false
    add_check_constraint :timekeeping_policy_settings, "time_cutoff_mode IN ('off', 'remind', 'lock')",
      name: :tk_policy_settings_cutoff_mode_check

    # A row's own trigger requires version to move up by one on every update.
    execute <<~SQL
      INSERT INTO timekeeping_policy_settings AS settings (company_id, time_cutoff_mode, created_at, updated_at)
      SELECT DISTINCT company_id, 'remind', now(), now()
      FROM company_module_switches
      WHERE key = '#{CUTOFF_CONTROLS_KEY}' AND turned_off_at IS NULL
      ON CONFLICT (company_id) DO UPDATE
        SET time_cutoff_mode = 'remind', version = settings.version + 1, updated_at = now()
    SQL
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_check_constraint :timekeeping_policy_settings, name: :tk_policy_settings_cutoff_mode_check
    remove_column :timekeeping_policy_settings, :time_cutoff_mode
  end
end
