# frozen_string_literal: true

# Certified payroll CP-1.3a: validates the foreign keys and check that
# 20261214120000 added NOT VALID to payroll_items and
# certified_payroll_time_entries. VALIDATE takes SHARE UPDATE EXCLUSIVE, so
# reads and writes continue while it scans; every existing row has the new
# columns NULL, so nothing can fail. Validation is skipped when already done.
class ValidateCertifiedPayrollConstraints < ActiveRecord::Migration[8.1]
  FOREIGN_KEYS = [
    [ :payroll_items, "fk_payroll_items_certified_switch" ],
    [ :certified_payroll_time_entries, "fk_certified_payroll_time_entries_wage_rate" ]
  ].freeze
  CHECK = [ :payroll_items, "payroll_items_certified_marker_pair" ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    FOREIGN_KEYS.each { |table, name| validate_foreign_key table, name: name unless validated?(name) }
    validate_check_constraint CHECK.first, name: CHECK.last unless validated?(CHECK.last)
  end

  # Validation can't be undone; 20261214120000's rollback drops the constraints.
  def down; end

  private

  def validated?(name)
    select_value("SELECT convalidated FROM pg_constraint WHERE conname = #{connection.quote(name)}") == true
  end
end
