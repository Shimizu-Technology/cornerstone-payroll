# frozen_string_literal: true

# How far a phone's reported GPS accuracy may widen a site's radius at
# clock-in. Every existing policy keeps today's 100 m; a company can set
# 0 to 250 m.
#
# timekeeping_location_policies is already an RLS table (lib/rls_tables.rb),
# and a new column inherits its policies. Lock-safe, as 20261215063000 is:
#   1. One short transaction (lock_timeout 5s) adds the column (a constant
#      default, so no table rewrite) and its check NOT VALID.
#   2. The check is validated on its own, under a session lock_timeout, with a
#      lock that lets writes through.
#   3. Rolling back locks the table, turns row security off for the
#      retained-data check (so a role under forced RLS fails closed instead of
#      seeing no rows), and refuses while any company has changed the allowance.
# Every step can be repeated after an interrupted run.
class AddAccuracyAllowanceToTimekeepingLocationPolicies < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :timekeeping_location_policies
  COLUMN = :accuracy_allowance_meters
  DEFAULT_METERS = 100
  CHECK = :timekeeping_location_policies_accuracy_allowance_check
  CHECK_SQL = "accuracy_allowance_meters BETWEEN 0 AND 250"
  LOCK_TIMEOUT = "5s"
  RETAINED_MESSAGE = "A company has changed its GPS accuracy allowance. " \
    "Set it back to #{DEFAULT_METERS} m on Site location rules, then roll back."

  def up
    in_short_transaction do
      add_column TABLE, COLUMN, :integer, default: DEFAULT_METERS, null: false unless column_exists?(TABLE, COLUMN)
      add_check_constraint TABLE, CHECK_SQL, name: CHECK, validate: false unless check_constraint_exists?(TABLE, name: CHECK)
    end

    with_session_lock_timeout { validate_check_constraint TABLE, name: CHECK }
  end

  def down
    in_short_transaction(lock: true) do
      if column_exists?(TABLE, COLUMN)
        refuse_if_allowance_retained!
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

  def refuse_if_allowance_retained!
    retained = select_value("SELECT 1 FROM #{TABLE} WHERE #{COLUMN} <> #{DEFAULT_METERS} LIMIT 1")
    raise ActiveRecord::IrreversibleMigration, RETAINED_MESSAGE if retained
  end
end
