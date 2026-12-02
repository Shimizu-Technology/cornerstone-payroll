# frozen_string_literal: true

# Validates the W-4 election constraints added NOT VALID in 20261202010000.
# VALIDATE takes a SHARE UPDATE EXCLUSIVE lock, so payroll keeps reading and
# writing elections while existing rows are checked. Each validation waits at
# most LOCK_TIMEOUT for that lock in its own transaction, and retries on
# contention instead of queueing behind a long-running statement.
class ValidateW4ElectionFoundations < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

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
  LOCK_TIMEOUT = "5s"
  ATTEMPTS = 5

  def up
    CONSTRAINTS.each { |name| with_lock_retry { validate_check_constraint TABLE, name: name } }
    with_lock_retry { validate_foreign_key TABLE, :users, column: :created_by_id }
  end

  def down
    # Validation leaves nothing to undo.
  end

  private

  def with_lock_retry
    attempt = 0
    begin
      attempt += 1
      connection.transaction(requires_new: true) do
        execute "SET LOCAL lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
        yield
      end
    rescue ActiveRecord::LockWaitTimeout
      raise if attempt >= ATTEMPTS

      sleep(attempt)
      retry
    end
  end
end
