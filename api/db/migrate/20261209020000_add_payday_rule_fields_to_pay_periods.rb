# frozen_string_literal: true

# The scheduled (nominal) payday and why the payday rule moved it, written
# when staff create or edit a regular pay period. pay_date stays the actual
# date. Existing rows stay null: no stored pay date is recomputed or moved.
class AddPaydayRuleFieldsToPayPeriods < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :pay_periods, :scheduled_pay_date, :date
    add_column :pay_periods, :pay_date_shift_reason, :text
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    remove_column :pay_periods, :pay_date_shift_reason
    remove_column :pay_periods, :scheduled_pay_date
  end
end
