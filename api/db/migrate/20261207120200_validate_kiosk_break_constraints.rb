# frozen_string_literal: true

# Validates M4's NOT VALID break checks (p1.08 B3, spec 8.1 M4c) under a lock
# that doesn't block writes.
class ValidateKioskBreakConstraints < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_breaks
  CONSTRAINTS = %i[
    timekeeping_breaks_phone_link_check timekeeping_breaks_manual_no_kiosk_check
    timekeeping_breaks_kiosk_check timekeeping_breaks_actor_check
  ].freeze

  def up
    CONSTRAINTS.each { |name| validate_check_constraint TABLE, name: name }
  end

  # Validation has nothing to undo; M4's down drops the constraints.
  def down; end
end
