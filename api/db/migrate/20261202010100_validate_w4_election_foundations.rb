# frozen_string_literal: true

# Validates the W-4 election constraints added NOT VALID in 20261202010000.
# VALIDATE takes a SHARE UPDATE EXCLUSIVE lock, so payroll keeps reading and
# writing elections while existing rows are checked.
class ValidateW4ElectionFoundations < ActiveRecord::Migration[8.1]
  TABLE = :employee_w4_elections
  CONSTRAINTS = %w[
    employee_w4_elections_source_check
    employee_w4_elections_receipt_method_check
    employee_w4_elections_received_on_check
    employee_w4_elections_exempt_check
    employee_w4_elections_exempt_year_check
    employee_w4_elections_nonresident_alien_check
    employee_w4_elections_unsigned_sources_check
  ].freeze

  def up
    CONSTRAINTS.each { |name| validate_check_constraint TABLE, name: name }
    validate_foreign_key TABLE, :users, column: :created_by_id
  end

  def down
    # Validation leaves nothing to undo.
  end
end
