# frozen_string_literal: true

# M9 (p1.08 B6): a shift correction can name the real unpaid meal intervals
# inside a long break, so the deduction lands on the right Guam dates.
class AddMealIntervalsToShiftCorrections < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :timekeeping_shift_corrections, :corrected_unpaid_meal_intervals, :jsonb, null: false, default: []
    add_check_constraint :timekeeping_shift_corrections,
      "jsonb_typeof(corrected_unpaid_meal_intervals) = 'array'",
      name: "tk_shift_corrections_meal_intervals_check"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # Corrections force RLS; without this the check below sees no rows.
    execute "SET LOCAL row_security = off"
    # Hold writers off until the column is gone, so no interval lands between the check and the drop.
    execute "LOCK TABLE timekeeping_shift_corrections IN ACCESS EXCLUSIVE MODE"
    if select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_shift_corrections WHERE corrected_unpaid_meal_intervals <> '[]'::jsonb)")
      raise ActiveRecord::IrreversibleMigration,
        "Shift corrections with unpaid meal intervals must be retained; dropping them would leave their deductions unplaced."
    end

    remove_check_constraint :timekeeping_shift_corrections, name: "tk_shift_corrections_meal_intervals_check"
    remove_column :timekeeping_shift_corrections, :corrected_unpaid_meal_intervals
  end
end
