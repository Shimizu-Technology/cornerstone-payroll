# frozen_string_literal: true

# Clock-out grace for auto-approval: how many minutes either side of a
# scheduled end still counts as on time when a shift is approved
# automatically. Nullable; blank means 0, today's behavior.
#
# timekeeping_clock_rules is already an RLS table (lib/rls_tables.rb), and a
# new column inherits its policies. The column and its check are added in one
# short transaction (lock_timeout 5s), the check NOT VALID; validation then
# runs on its own, with a lock that lets writes through. Every step can be
# repeated after an interrupted run.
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
    transaction do
      execute "SET LOCAL lock_timeout = '#{LOCK_TIMEOUT}'"
      add_column TABLE, COLUMN, :integer, null: true unless column_exists?(TABLE, COLUMN)
      unless check_constraint_exists?(TABLE, name: CHECK)
        add_check_constraint TABLE, CHECK_SQL, name: CHECK, validate: false
      end
    end
    validate_check_constraint TABLE, name: CHECK
  end

  def down
    if column_exists?(TABLE, COLUMN) &&
        select_value("SELECT 1 FROM #{TABLE} WHERE #{COLUMN} IS NOT NULL AND #{COLUMN} > 0 LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, RETAINED_MESSAGE
    end

    transaction do
      execute "SET LOCAL lock_timeout = '#{LOCK_TIMEOUT}'"
      remove_check_constraint TABLE, name: CHECK if check_constraint_exists?(TABLE, name: CHECK)
      remove_column TABLE, COLUMN if column_exists?(TABLE, COLUMN)
    end
  end
end
