# frozen_string_literal: true

# Clock-out grace for auto-approval: how many minutes either side of a
# scheduled end still counts as on time when a shift is approved
# automatically. Nullable; blank means 0, today's behavior.
#
# timekeeping_clock_rules is already an RLS table (lib/rls_tables.rb), and a
# new column inherits its policies. Lock-safe, as 20261215063000 is:
#   1. One short transaction (lock_timeout 5s) adds the column and its check NOT VALID.
#   2. The check is validated on its own, under a session lock_timeout, with a
#      lock that lets writes through.
#   3. Rolling back locks the table, turns row security off for the
#      retained-data check (so a role under forced RLS fails closed instead of
#      seeing no rows), and refuses while any company has a grace saved.
# Every step can be repeated after an interrupted run.
class AddClockOutGraceToTimekeepingClockRules < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :timekeeping_clock_rules
  COLUMN = :auto_approve_clock_out_grace_minutes
  CHECK = :tk_clock_rules_clock_out_grace_check
  CHECK_SQL = "auto_approve_clock_out_grace_minutes IS NULL OR " \
    "auto_approve_clock_out_grace_minutes >= 0 AND auto_approve_clock_out_grace_minutes <= 30"
  LOCK_TIMEOUT = "5s"
  RETAINED_MESSAGE = "A company has a clock-out grace saved. Clear it on Clock rules, then roll back."

  def up
    in_short_transaction do
      add_column TABLE, COLUMN, :integer, null: true unless column_exists?(TABLE, COLUMN)
      add_check_constraint TABLE, CHECK_SQL, name: CHECK, validate: false unless check_constraint_exists?(TABLE, name: CHECK)
    end

    with_session_lock_timeout { validate_check_constraint TABLE, name: CHECK }
  end

  def down
    in_short_transaction(lock: true) do
      if column_exists?(TABLE, COLUMN)
        refuse_if_grace_retained!
        remove_check_constraint TABLE, name: CHECK if check_constraint_exists?(TABLE, name: CHECK)
        remove_column TABLE, COLUMN
      end
    end
  end

  private

  # SET LOCAL needs a transaction, which disable_ddl_transaction! no longer provides.
  def in_short_transaction(lock: false)
    connection.transaction do
      execute "SET LOCAL lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
      if lock
        execute "SET LOCAL row_security = off"
        execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
      end
      yield
    end
  end

  # Validation runs outside a transaction, so SET LOCAL would have no effect.
  def with_session_lock_timeout
    previous = select_value("SHOW lock_timeout")
    execute "SET lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
    yield
  ensure
    execute "SET lock_timeout = #{connection.quote(previous || '0')}"
  end

  def refuse_if_grace_retained!
    retained = select_value("SELECT 1 FROM #{TABLE} WHERE #{COLUMN} IS NOT NULL AND #{COLUMN} > 0 LIMIT 1")
    raise ActiveRecord::IrreversibleMigration, RETAINED_MESSAGE if retained
  end
end
