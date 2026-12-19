# frozen_string_literal: true

class LimitTimekeepingShiftWorkedSeconds < ActiveRecord::Migration[8.1]
  CONSTRAINT = :timekeeping_shifts_worked_seconds_within_interval

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_check_constraint :timekeeping_shifts,
      "worked_seconds <= round(EXTRACT(EPOCH FROM (clocked_out_at - clocked_in_at)))",
      name: CONSTRAINT
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_check_constraint :timekeeping_shifts, name: CONSTRAINT
  end
end
