# frozen_string_literal: true

class AddPaydayExceptionToCompanyPaySchedules < ActiveRecord::Migration[8.1]
  def change
    add_column :company_pay_schedules, :payday_exception_reason, :text
    add_column :company_pay_schedules, :payday_exception_ends_on, :date
  end
end
