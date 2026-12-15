# frozen_string_literal: true

require_relative "support/timekeeping_breaks_and_recovery_guards"

class ConfigureTimekeepingBreakLengths < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :timekeeping_policy_settings, :rest_break_minutes, :integer, default: 15, null: false
    add_column :timekeeping_policy_settings, :minimum_unpaid_meal_minutes, :integer, default: 30, null: false
    add_check_constraint :timekeeping_policy_settings,
      "rest_break_minutes BETWEEN 1 AND 60 AND rest_break_minutes <= long_rest_threshold_minutes",
      name: :tk_policy_rest_length_check
    add_check_constraint :timekeeping_policy_settings,
      "minimum_unpaid_meal_minutes BETWEEN 30 AND 180 AND minimum_unpaid_meal_minutes <= long_meal_threshold_minutes",
      name: :tk_policy_meal_minimum_check

    add_column :timekeeping_breaks, :minimum_unpaid_meal_seconds, :integer, default: 1800, null: false
    add_check_constraint :timekeeping_breaks, "minimum_unpaid_meal_seconds >= 1800", name: :tk_break_meal_floor_check
    replace_compensation_check(recorded_minimum: true)
    replace_offered_types(%w[paid_rest unpaid_meal on_duty_meal])

    execute TimekeepingBreaksAndRecoveryGuards.schema_sql(include_kiosk: true, include_worker_undo: true, include_meal_minimum: true)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TimekeepingBreaksAndRecoveryGuards.schema_sql(include_kiosk: true, include_worker_undo: true)
    replace_offered_types(%w[paid_rest unpaid_meal])
    replace_compensation_check(recorded_minimum: false)
    remove_column :timekeeping_breaks, :minimum_unpaid_meal_seconds
    remove_column :timekeeping_policy_settings, :minimum_unpaid_meal_minutes
    remove_column :timekeeping_policy_settings, :rest_break_minutes
  end

  private

  def replace_offered_types(types)
    remove_check_constraint :timekeeping_kiosk_settings, name: :tk_kiosk_settings_break_types_check
    add_check_constraint :timekeeping_kiosk_settings,
      "break_types <@ ARRAY[#{types.map { |type| connection.quote(type) }.join(', ')}]::varchar[]",
      name: :tk_kiosk_settings_break_types_check
  end

  # The lifecycle check independently ties duration_seconds to the floored, exact interval.
  def replace_compensation_check(recorded_minimum:)
    minimum_met = recorded_minimum ? "duration_seconds >= minimum_unpaid_meal_seconds" : "(ended_at - started_at) >= INTERVAL '30 minutes'"
    active_guard = "AND (status <> 'active' OR paid = true)" if recorded_minimum
    remove_check_constraint :timekeeping_breaks, name: :timekeeping_breaks_compensation_check
    add_check_constraint :timekeeping_breaks, <<~SQL.squish, name: :timekeeping_breaks_compensation_check
      status = 'undone' OR (
        (break_type NOT IN ('paid_rest', 'on_duty_meal') OR (paid = true AND qualifying_unpaid_meal = false))
        #{active_guard}
        AND (break_type <> 'on_duty_meal' OR fully_relieved IS DISTINCT FROM true)
        AND (
          qualifying_unpaid_meal = false
          OR (
            break_type = 'unpaid_meal' AND status = 'completed'
            AND fully_relieved IS TRUE AND #{minimum_met}
            AND duration_seconds >= 1800 AND paid = false
          )
        )
        AND (
          break_type <> 'unpaid_meal' OR status <> 'completed'
          OR (
            qualifying_unpaid_meal = (fully_relieved IS TRUE AND #{minimum_met})
            AND paid = (NOT (fully_relieved IS TRUE AND #{minimum_met}))
          )
        )
      )
    SQL
  end
end
