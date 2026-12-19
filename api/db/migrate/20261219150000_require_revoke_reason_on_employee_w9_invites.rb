# frozen_string_literal: true

# #1420, slice 1b. Every revoked W-9 link records why it closed. Slice 1a
# added the column and the check on its values (w9_invites_revoke_reason_check,
# unchanged here); this adds the rule that a revoked link has one.
#
# Revoked links from before 1a have none. Spec v3 §5.1 fills them with
# "reissued": before 1a, links were revoked only by a reissue or by an email
# change, and nothing reads the reason of a link that closed before it was
# recorded. Only rows that are revoked and have no reason change, so the
# backfill is safe on any data and does nothing on a second run.
#
# The constraint goes on first (NOT VALID, so new writes must follow it from
# here), then the backfill, then validation, all in one transaction that holds
# the table lock from the first step: no row can be revoked without a reason
# between the backfill and the check. The backfill runs in the system scope,
# which sees every company's rows; validation reads the whole table whatever
# that scope is, so a row the backfill missed fails the migration instead of
# being skipped.
class RequireRevokeReasonOnEmployeeW9Invites < ActiveRecord::Migration[8.1]
  TABLE = :employee_w9_invites
  CONSTRAINT = :w9_invites_revoked_reason_required_check
  BACKFILL_REASON = "reissued"

  def up
    TenantScope.as_system(reason: "Require a reason on revoked W-9 links") do
      execute "SET LOCAL lock_timeout = '5s'"
      add_check_constraint TABLE, "status <> 'revoked' OR revoke_reason IS NOT NULL", name: CONSTRAINT, validate: false
      filled = exec_update(<<~SQL.squish)
        UPDATE employee_w9_invites SET revoke_reason = '#{BACKFILL_REASON}'
        WHERE status = 'revoked' AND revoke_reason IS NULL
      SQL
      say "Recorded \"#{BACKFILL_REASON}\" on #{filled} revoked W-9 link(s) that had no reason", true
      validate_check_constraint TABLE, name: CONSTRAINT
    end
  end

  # The backfilled reasons stay: they pass 1a's check, which this leaves alone.
  def down
    TenantScope.as_system(reason: "Remove the required reason on revoked W-9 links") do
      execute "SET LOCAL lock_timeout = '5s'"
      remove_check_constraint TABLE, name: CONSTRAINT
    end
  end
end
