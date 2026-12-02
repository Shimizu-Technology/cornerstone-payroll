# frozen_string_literal: true

# Builds the lookup index and validates the constraints added NOT VALID in
# 20261202160000. The index is built CONCURRENTLY and VALIDATE takes only a
# SHARE UPDATE EXCLUSIVE lock, so payroll keeps reading and writing elections.
# Each validation waits at most LOCK_TIMEOUT for that lock in its own
# transaction and retries on contention.
class ValidateCorrectsElectionOnEmployeeW4Elections < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :employee_w4_elections
  INDEX = "idx_employee_w4_elections_corrects_election"
  # Named here, not read from the earlier migration's class: a fresh retry process
  # skips that migration and never loads its constants.
  FOREIGN_KEY = "fk_employee_w4_elections_corrects_same_worker"
  CHECK = "employee_w4_elections_corrects_distinct_check"
  LOCK_TIMEOUT = "5s"
  ATTEMPTS = 5

  def up
    invalid = select_value(<<~SQL)
      SELECT 1
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND c.relname = #{connection.quote(INDEX)} AND NOT i.indisvalid
    SQL
    execute "DROP INDEX CONCURRENTLY IF EXISTS #{INDEX}" if invalid
    execute <<~SQL
      CREATE INDEX CONCURRENTLY IF NOT EXISTS #{INDEX}
      ON #{TABLE} (company_id, employee_id, corrects_election_id)
      WHERE corrects_election_id IS NOT NULL
    SQL

    with_lock_retry { validate_check_constraint TABLE, name: CHECK }
    with_lock_retry { validate_foreign_key TABLE, name: FOREIGN_KEY }
  end

  def down
    execute "DROP INDEX CONCURRENTLY IF EXISTS #{INDEX}"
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
