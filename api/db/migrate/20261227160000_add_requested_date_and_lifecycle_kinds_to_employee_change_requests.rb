# frozen_string_literal: true

# Piece 2b: a client in approval-first mode asks Cornerstone for a raise, says
# someone left, or asks to bring someone back.
#
# - requested_effective_on: the date the client asked for (the raise's start
#   date, the last day, or the return date). Nullable, so every existing row
#   stays as it is and the running app version, which doesn't know the column,
#   keeps inserting rows without it.
# - request_kind gains "termination" and "rehire". The old app version still
#   validates kinds against create/update/w4, so it can neither create nor
#   approve one of the new rows (its update! fails validation and rolls back).
#
# Each constraint is added NOT VALID and then validated. It all runs in one
# transaction, so the table stays locked until the end; that is milliseconds
# at this table's size, and lock_timeout makes it fail fast rather than queue
# behind live traffic. Rolling back is refused once a row uses the new kinds or
# a requested date, because the older schema can't hold them.
class AddRequestedDateAndLifecycleKindsToEmployeeChangeRequests < ActiveRecord::Migration[8.1]
  KIND_CHECK = "employee_change_requests_kind_check"
  DATE_CHECK = "employee_change_requests_requested_on_check"
  OLD_KINDS = "request_kind IN ('create', 'update', 'w4')"
  NEW_KINDS = "request_kind IN ('create', 'update', 'w4', 'termination', 'rehire')"
  # A leaving or return always carries its date; only raises (update), leaving
  # and returns may carry one.
  DATE_RULE = "(request_kind NOT IN ('termination', 'rehire') OR requested_effective_on IS NOT NULL) AND " \
    "(requested_effective_on IS NULL OR request_kind IN ('update', 'termination', 'rehire'))"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :employee_change_requests, :requested_effective_on, :date

    remove_check_constraint :employee_change_requests, name: KIND_CHECK
    add_check_constraint :employee_change_requests, NEW_KINDS, name: KIND_CHECK, validate: false
    validate_check_constraint :employee_change_requests, name: KIND_CHECK

    add_check_constraint :employee_change_requests, DATE_RULE, name: DATE_CHECK, validate: false
    validate_check_constraint :employee_change_requests, name: DATE_CHECK
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # Lock first, so a dated raise a client is saving right now is either
    # committed before the count (and refuses the rollback) or waits for it.
    execute "LOCK TABLE employee_change_requests IN ACCESS EXCLUSIVE MODE"
    in_use = select_value(<<~SQL.squish).to_i
      SELECT COUNT(*) FROM employee_change_requests
      WHERE request_kind IN ('termination', 'rehire') OR requested_effective_on IS NOT NULL
    SQL
    if in_use.positive?
      raise ActiveRecord::IrreversibleMigration,
        "#{in_use} employee change request(s) already use a requested date or the termination/rehire kinds. " \
        "Roll forward instead; the older schema can't hold them."
    end

    remove_check_constraint :employee_change_requests, name: DATE_CHECK
    remove_check_constraint :employee_change_requests, name: KIND_CHECK
    add_check_constraint :employee_change_requests, OLD_KINDS, name: KIND_CHECK, validate: false
    validate_check_constraint :employee_change_requests, name: KIND_CHECK
    remove_column :employee_change_requests, :requested_effective_on
  end
end
