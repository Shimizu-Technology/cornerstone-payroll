# frozen_string_literal: true

class ValidateSemimonthlyNthWeekdaysCompanyPaySchedules < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    validate_check_constraint :company_pay_schedules, name: :company_pay_schedules_period_rule_check
    validate_check_constraint :company_pay_schedules, name: :company_pay_schedules_semimonthly_weekday_check
    validate_check_constraint :company_pay_schedules, name: :company_pay_schedules_semimonthly_ordinals_check
    validate_check_constraint :company_pay_schedules, name: :company_pay_schedules_semimonthly_nth_weekdays_check
  end

  def down
    # Constraint validation is a no-op on rollback.
  end
end
