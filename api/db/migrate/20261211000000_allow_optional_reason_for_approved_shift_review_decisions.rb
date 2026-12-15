# frozen_string_literal: true

# Allows approved shift review decisions (when overtime is not denied as
# unauthorized) to omit a reason, storing NULL instead of requiring text.
# Non-approved decisions (needs_correction, denied) and denied_unauthorized OT
# decisions still require a non-blank reason of 1..1000 characters.
#
# Zero new tables — RLS table count remains unchanged.
class AllowOptionalReasonForApprovedShiftReviewDecisions < ActiveRecord::Migration[8.1]
  CONSTRAINT_NAME = "tk_shift_review_decisions_reason_check"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"

    change_column_null :timekeeping_shift_review_decisions, :reason, true

    remove_check_constraint :timekeeping_shift_review_decisions, name: CONSTRAINT_NAME
    add_check_constraint :timekeeping_shift_review_decisions, <<~SQL.squish, name: CONSTRAINT_NAME, validate: false
      (
        review_status = 'approved'
        AND overtime_authorization_status <> 'denied_unauthorized'
        AND (reason IS NULL OR (char_length(btrim(reason)) >= 1 AND char_length(btrim(reason)) <= 1000))
      ) OR (
        (review_status IN ('denied', 'needs_correction') OR overtime_authorization_status = 'denied_unauthorized')
        AND reason IS NOT NULL
        AND char_length(btrim(reason)) >= 1
        AND char_length(btrim(reason)) <= 1000
      )
    SQL
    validate_check_constraint :timekeeping_shift_review_decisions, name: CONSTRAINT_NAME
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE timekeeping_shift_review_decisions IN ACCESS EXCLUSIVE MODE"

    if connection.select_value("SELECT EXISTS (SELECT 1 FROM timekeeping_shift_review_decisions WHERE reason IS NULL)")
      raise ActiveRecord::IrreversibleMigration,
        "Cannot restore NOT NULL on timekeeping_shift_review_decisions.reason while approved decisions with NULL reason exist."
    end

    remove_check_constraint :timekeeping_shift_review_decisions, name: CONSTRAINT_NAME
    add_check_constraint :timekeeping_shift_review_decisions,
      "char_length(btrim(reason)) BETWEEN 1 AND 1000",
      name: CONSTRAINT_NAME,
      validate: false
    validate_check_constraint :timekeeping_shift_review_decisions, name: CONSTRAINT_NAME
    change_column_null :timekeeping_shift_review_decisions, :reason, false
  end
end
