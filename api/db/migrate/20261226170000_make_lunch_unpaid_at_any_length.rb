# frozen_string_literal: true

# A completed lunch is unpaid whatever its length (company decision, Dec 26,
# 2026). Until now a lunch under 30 minutes was paid.
#
# - timekeeping_breaks.minimum_unpaid_meal_seconds: new breaks record 0, so
#   tk_break_meal_floor_check drops its floor from 1800 to 0 and the column
#   default follows. Recorded breaks keep their own snapshot (1800) and pay.
# - timekeeping_breaks_compensation_check: the formula stays "relieved and at
#   least the recorded minimum"; only the extra "duration_seconds >= 1800" on
#   a qualifying meal goes.
# - tk_break_types_pay_check: a lunch type's legacy minimum_unpaid_minutes may
#   be 0 (what new code writes), and its expected length no longer has to
#   reach that minimum.
# - tk_policy_meal_minimum_check: the company lunch minimum is no longer a
#   setting; the column stays for code still running during the deploy, and
#   no longer has to stay under the long-lunch limit.
#
# Every new check accepts everything the old one did, so code from before
# this change (which still writes 1800 and 30) keeps working mid-deploy. The
# rollback refuses once a row relies on the looser checks.
# Code from before this change can't save a break or lunch type whose minimum
# is 0, so once one exists, fix forward instead of redeploying older code.
class MakeLunchUnpaidAtAnyLength < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    change_column_default :timekeeping_breaks, :minimum_unpaid_meal_seconds, from: 1800, to: 0
    replace_check :timekeeping_breaks, :tk_break_meal_floor_check, "minimum_unpaid_meal_seconds >= 0"
    replace_compensation_check(any_length: true)
    replace_check :timekeeping_break_types, :tk_break_types_pay_check, break_types_pay_sql(any_length: true)
    replace_check :timekeeping_policy_settings, :tk_policy_meal_minimum_check, policy_meal_minimum_sql(any_length: true)
  end

  # The locks are held through the checks, so a row written concurrently
  # either commits first (and refuses the rollback) or waits for it.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE timekeeping_breaks, timekeeping_break_types, timekeeping_policy_settings IN ACCESS EXCLUSIVE MODE"
    refusals = {
      "timekeeping_breaks" => "SELECT EXISTS (SELECT 1 FROM timekeeping_breaks WHERE minimum_unpaid_meal_seconds < 1800 " \
        "OR (qualifying_unpaid_meal AND duration_seconds < 1800))",
      "timekeeping_break_types" => "SELECT EXISTS (SELECT 1 FROM timekeeping_break_types WHERE kind = 'unpaid_meal' " \
        "AND (minimum_unpaid_minutes < 30 OR expected_minutes < minimum_unpaid_minutes))",
      "timekeeping_policy_settings" => "SELECT EXISTS (SELECT 1 FROM timekeeping_policy_settings " \
        "WHERE minimum_unpaid_meal_minutes > long_meal_threshold_minutes)"
    }
    refusals.each do |table, sql|
      next unless connection.select_value(sql)

      raise ActiveRecord::IrreversibleMigration,
        "#{table} has rows recorded under the any-length lunch rule. Roll forward instead; older code cannot save these rows."
    end

    replace_check :timekeeping_policy_settings, :tk_policy_meal_minimum_check, policy_meal_minimum_sql(any_length: false)
    replace_check :timekeeping_break_types, :tk_break_types_pay_check, break_types_pay_sql(any_length: false)
    replace_compensation_check(any_length: false)
    replace_check :timekeeping_breaks, :tk_break_meal_floor_check, "minimum_unpaid_meal_seconds >= 1800"
    change_column_default :timekeeping_breaks, :minimum_unpaid_meal_seconds, from: 0, to: 1800
  end

  private

  def replace_check(table, name, sql)
    remove_check_constraint table, name: name
    add_check_constraint table, sql, name: name
  end

  # 20261213034339's check, with the 30-minute floor only in the old shape.
  def replace_compensation_check(any_length:)
    minimum_met = "duration_seconds >= minimum_unpaid_meal_seconds"
    floor = any_length ? "" : "AND duration_seconds >= 1800"
    replace_check :timekeeping_breaks, :timekeeping_breaks_compensation_check, <<~SQL.squish
      status = 'undone' OR (
        (break_type NOT IN ('paid_rest', 'on_duty_meal') OR (paid = true AND qualifying_unpaid_meal = false))
        AND (status <> 'active' OR paid = true)
        AND (break_type <> 'on_duty_meal' OR fully_relieved IS DISTINCT FROM true)
        AND (
          qualifying_unpaid_meal = false
          OR (
            break_type = 'unpaid_meal' AND status = 'completed'
            AND fully_relieved IS TRUE AND #{minimum_met}
            #{floor} AND paid = false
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

  def break_types_pay_sql(any_length:)
    unpaid = if any_length
      "minimum_unpaid_minutes BETWEEN 0 AND 180"
    else
      "minimum_unpaid_minutes BETWEEN 30 AND 180 AND expected_minutes >= minimum_unpaid_minutes"
    end
    <<~SQL.squish
      (kind = 'unpaid_meal' AND paid = false AND minimum_unpaid_minutes IS NOT NULL AND #{unpaid})
      OR (kind IN ('paid_rest', 'on_duty_meal') AND paid = true AND minimum_unpaid_minutes IS NULL)
    SQL
  end

  def policy_meal_minimum_sql(any_length:)
    sql = "minimum_unpaid_meal_minutes BETWEEN 30 AND 180"
    any_length ? sql : "#{sql} AND minimum_unpaid_meal_minutes <= long_meal_threshold_minutes"
  end
end
