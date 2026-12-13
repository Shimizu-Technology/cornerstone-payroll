# frozen_string_literal: true

# Validates M7a's NOT VALID checks and foreign keys (p1.08 B3, spec 8.1 M7c)
# under a lock that doesn't block writes, after M7a's short exclusive lock.
class ValidateReviewExceptionConstraints < ActiveRecord::Migration[8.1]
  TABLE = :timekeeping_shift_exceptions
  CONSTRAINTS = %i[
    timekeeping_shift_exceptions_type_check timekeeping_shift_exceptions_channel_check
    timekeeping_shift_exceptions_worker_report_check timekeeping_shift_exceptions_review_check
    timekeeping_shift_exceptions_long_break_check timekeeping_shift_exceptions_kiosk_types_check
    timekeeping_shift_exceptions_review_action_check timekeeping_shift_exceptions_kiosk_check
    timekeeping_shift_exceptions_non_kiosk_ids_check timekeeping_shift_exceptions_actor_check
  ].freeze
  FOREIGN_KEYS = %i[fk_timekeeping_shift_exceptions_kiosk_device fk_timekeeping_shift_exceptions_kiosk_session].freeze

  def up
    CONSTRAINTS.each { |name| validate_check_constraint TABLE, name: name }
    FOREIGN_KEYS.each { |name| validate_foreign_key TABLE, name: name }
  end

  # Validation has nothing to undo; M7a's down drops the constraints. A change
  # method would raise IrreversibleMigration on db:migrate:down [R4-B2].
  def down; end
end
