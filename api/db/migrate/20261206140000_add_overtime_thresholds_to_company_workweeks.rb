# frozen_string_literal: true

class AddOvertimeThresholdsToCompanyWorkweeks < ActiveRecord::Migration[8.1]
  WEEKLY_THRESHOLD_CHECK = :company_workweeks_weekly_ot_threshold_check
  DAILY_THRESHOLD_CHECK = :company_workweeks_daily_ot_threshold_check

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :company_workweeks, :weekly_overtime_threshold_hours, :decimal,
      precision: 5, scale: 2, null: false, default: "40.0"
    add_column :company_workweeks, :daily_overtime_threshold_hours, :decimal,
      precision: 5, scale: 2, null: true

    add_check_constraint :company_workweeks,
      "weekly_overtime_threshold_hours > 0 AND weekly_overtime_threshold_hours <= 168",
      name: WEEKLY_THRESHOLD_CHECK
    add_check_constraint :company_workweeks,
      "daily_overtime_threshold_hours IS NULL OR (daily_overtime_threshold_hours > 0 AND daily_overtime_threshold_hours <= 24)",
      name: DAILY_THRESHOLD_CHECK
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE company_workweeks IN ACCESS EXCLUSIVE MODE"

    has_custom_thresholds = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1
        FROM company_workweeks
        WHERE daily_overtime_threshold_hours IS NOT NULL
           OR weekly_overtime_threshold_hours <> 40.0
      )
    SQL

    if has_custom_thresholds
      raise ActiveRecord::IrreversibleMigration,
        "Custom company workweek overtime thresholds exist; rolling back would discard configured overtime rules."
    end

    remove_check_constraint :company_workweeks, name: DAILY_THRESHOLD_CHECK
    remove_check_constraint :company_workweeks, name: WEEKLY_THRESHOLD_CHECK
    remove_column :company_workweeks, :daily_overtime_threshold_hours
    remove_column :company_workweeks, :weekly_overtime_threshold_hours
  end
end
