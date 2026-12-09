# frozen_string_literal: true

# The payday rule's stored fields.
#
# pay_periods: the scheduled (nominal) payday and why the rule moved it,
# written when staff create or edit a regular pay period. pay_date stays the
# actual date. Existing rows stay null: no stored pay date is moved.
#
# companies.payday_rule_baseline: the rule a company uses until staff choose
# one for it. Every company that exists now keeps today's behavior
# ("no_shift", scheduled dates never move), even one that inherits firm
# defaults; companies created later leave it null and take the firm default
# or the researched default (PaydayRule.unset_rule_for).
# payday_rule_baseline_until: the effective date staff reset the rule or
# adopted firm defaults; the baseline applies before it (null: always).
class AddPaydayRuleFieldsToPayPeriods < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    # companies before pay_periods, the order payroll writers lock them in.
    add_column :companies, :payday_rule_baseline, :string
    add_column :companies, :payday_rule_baseline_until, :date
    add_check_constraint :companies, "payday_rule_baseline IS NULL OR payday_rule_baseline = 'no_shift'",
      name: "companies_payday_rule_baseline_allowed"
    add_check_constraint :companies, "payday_rule_baseline_until IS NULL OR payday_rule_baseline IS NOT NULL",
      name: "companies_payday_rule_baseline_until_needs_baseline"
    execute "UPDATE companies SET payday_rule_baseline = 'no_shift'"
    add_column :pay_periods, :scheduled_pay_date, :date
    add_column :pay_periods, :pay_date_shift_reason, :text
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    remove_check_constraint :companies, name: "companies_payday_rule_baseline_until_needs_baseline"
    remove_check_constraint :companies, name: "companies_payday_rule_baseline_allowed"
    remove_column :companies, :payday_rule_baseline_until
    remove_column :companies, :payday_rule_baseline
    remove_column :pay_periods, :pay_date_shift_reason
    remove_column :pay_periods, :scheduled_pay_date
  end
end
