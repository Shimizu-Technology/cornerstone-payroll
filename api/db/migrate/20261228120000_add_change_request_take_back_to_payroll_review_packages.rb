# frozen_string_literal: true

# A client can take back a change request on a payroll draft (piece 2a).
# The request itself (changes_requested_*) is never cleared: these two
# columns add who took it back and when, on the same row. The row is then
# retired (status superseded) and the same payroll is shared again as the
# next row, so each request and each take-back keeps its own row.
#
# Adding nullable columns without a default rewrites no rows, and every
# existing row has both empty, so the check holds for old rows and code from
# before this change never reads or writes them. The rollback drops the
# check, the key and both columns, and whatever take-backs were saved in them.
class AddChangeRequestTakeBackToPayrollReviewPackages < ActiveRecord::Migration[8.1]
  CHECK_NAME = "payroll_review_change_request_take_back_shape"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :payroll_review_packages, :change_request_withdrawn_at, :datetime
    add_column :payroll_review_packages, :change_request_withdrawn_by_id, :bigint
    add_index :payroll_review_packages, :change_request_withdrawn_by_id,
      name: "idx_payroll_review_packages_withdrawn_by"
    add_foreign_key :payroll_review_packages, :users, column: :change_request_withdrawn_by_id
    # Both or neither; only a row with a request can have a take-back, never
    # before the request, and a row whose request was taken back is retired.
    add_check_constraint :payroll_review_packages,
      "(change_request_withdrawn_at IS NULL AND change_request_withdrawn_by_id IS NULL) OR " \
      "(change_request_withdrawn_at IS NOT NULL AND change_request_withdrawn_by_id IS NOT NULL AND " \
      "changes_requested_at IS NOT NULL AND change_request_withdrawn_at >= changes_requested_at AND " \
      "status = 'superseded')",
      name: CHECK_NAME
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    remove_check_constraint :payroll_review_packages, name: CHECK_NAME
    remove_foreign_key :payroll_review_packages, column: :change_request_withdrawn_by_id
    remove_index :payroll_review_packages, name: "idx_payroll_review_packages_withdrawn_by"
    remove_column :payroll_review_packages, :change_request_withdrawn_by_id
    remove_column :payroll_review_packages, :change_request_withdrawn_at
  end
end
