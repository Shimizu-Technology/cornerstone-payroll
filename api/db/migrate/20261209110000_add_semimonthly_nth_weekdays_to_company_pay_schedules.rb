# frozen_string_literal: true

class AddSemimonthlyNthWeekdaysToCompanyPaySchedules < ActiveRecord::Migration[8.1]
  PERIOD_RULE_CONSTRAINT = "company_pay_schedules_period_rule_check"
  WEEKDAY_CONSTRAINT = "company_pay_schedules_semimonthly_weekday_check"
  ORDINALS_CONSTRAINT = "company_pay_schedules_semimonthly_ordinals_check"
  CONFIG_CONSTRAINT = "company_pay_schedules_semimonthly_nth_weekdays_check"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE company_pay_schedules IN ACCESS EXCLUSIVE MODE"

    add_column :company_pay_schedules, :semimonthly_weekday, :integer
    add_column :company_pay_schedules, :semimonthly_first_ordinal, :integer
    add_column :company_pay_schedules, :semimonthly_second_ordinal, :integer

    remove_check_constraint :company_pay_schedules, name: PERIOD_RULE_CONSTRAINT
    add_check_constraint :company_pay_schedules,
      "period_rule IN ('manual', 'weekly', 'biweekly', 'semimonthly', 'semimonthly_nth_weekdays')",
      name: PERIOD_RULE_CONSTRAINT,
      validate: false

    add_check_constraint :company_pay_schedules,
      "semimonthly_weekday IS NULL OR (semimonthly_weekday >= 0 AND semimonthly_weekday <= 6)",
      name: WEEKDAY_CONSTRAINT,
      validate: false

    add_check_constraint :company_pay_schedules,
      "(semimonthly_first_ordinal IS NULL AND semimonthly_second_ordinal IS NULL) OR (" \
      "semimonthly_first_ordinal IN (1, 2) " \
      "AND semimonthly_second_ordinal IN (3, 4, -1) " \
      "AND (semimonthly_second_ordinal = -1 OR semimonthly_second_ordinal >= semimonthly_first_ordinal + 2))",
      name: ORDINALS_CONSTRAINT,
      validate: false

    add_check_constraint :company_pay_schedules,
      "(period_rule <> 'semimonthly_nth_weekdays' " \
      "AND semimonthly_weekday IS NULL " \
      "AND semimonthly_first_ordinal IS NULL " \
      "AND semimonthly_second_ordinal IS NULL) OR (" \
      "period_rule = 'semimonthly_nth_weekdays' " \
      "AND frequency = 'semimonthly' " \
      "AND pay_date_rule = 'days_after_period_end' " \
      "AND pay_date_offset_days IS NOT NULL " \
      "AND semimonthly_weekday IS NOT NULL " \
      "AND semimonthly_first_ordinal IS NOT NULL " \
      "AND semimonthly_second_ordinal IS NOT NULL " \
      "AND period_start_weekday IS NULL " \
      "AND period_anchor_date IS NULL)",
      name: CONFIG_CONSTRAINT,
      validate: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE company_pay_schedules IN ACCESS EXCLUSIVE MODE"

    if connection.select_value("SELECT EXISTS (SELECT 1 FROM company_pay_schedules WHERE period_rule = 'semimonthly_nth_weekdays')")
      raise ActiveRecord::IrreversibleMigration,
        "Explicitly migrate or remove semimonthly_nth_weekdays schedules before rolling back this migration."
    end

    remove_check_constraint :company_pay_schedules, name: CONFIG_CONSTRAINT
    remove_check_constraint :company_pay_schedules, name: ORDINALS_CONSTRAINT
    remove_check_constraint :company_pay_schedules, name: WEEKDAY_CONSTRAINT
    remove_check_constraint :company_pay_schedules, name: PERIOD_RULE_CONSTRAINT
    add_check_constraint :company_pay_schedules,
      "period_rule IN ('manual', 'weekly', 'biweekly', 'semimonthly')",
      name: PERIOD_RULE_CONSTRAINT

    remove_column :company_pay_schedules, :semimonthly_second_ordinal, :integer
    remove_column :company_pay_schedules, :semimonthly_first_ordinal, :integer
    remove_column :company_pay_schedules, :semimonthly_weekday, :integer
  end
end
