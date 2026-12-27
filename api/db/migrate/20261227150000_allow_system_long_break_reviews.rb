# frozen_string_literal: true

# Piece 1b: the 12-hour automatic close (Timekeeping::StuckShifts) can record
# a long-break review for a lunch left open past the company's limit. Until
# now every non-kiosk shift exception had to name a person
# (timekeeping_shift_exceptions_actor_check), and the automatic close has
# none, so such a lunch stayed paid with nothing asking a reviewer to settle
# it. capture_channel "system" is allowed for a long_break_review only, with
# no actor, link, kiosk device or session. Only these checks change:
#   - channel_check, worker_report_check and long_break_check allow "system";
#   - actor_check lets a system row have no actor;
#   - the new system_check limits "system" to that one shape.
# Each replaced check is added NOT VALID inside one short transaction (under
# a 5s lock_timeout), then validated in its own transaction, which takes
# SHARE UPDATE EXCLUSIVE, so writers keep working. A rerun after an
# interruption skips what is already done. Rows already in the table are not
# touched. Rolling back fails while any system review exists, because review
# history is retained.
class AllowSystemLongBreakReviews < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :timekeeping_shift_exceptions
  SYSTEM_CHECK = :timekeeping_shift_exceptions_system_check
  SYSTEM_CHECK_SQL = "capture_channel <> 'system' OR (exception_type = 'long_break_review' AND authority_kind = 'worker_report' " \
                     "AND actor_user_id IS NULL AND employee_account_link_id IS NULL AND kiosk_device_id IS NULL " \
                     "AND kiosk_session_id IS NULL)"
  # name => [before, after]
  CHECKS = {
    timekeeping_shift_exceptions_channel_check: [
      "capture_channel IN ('phone', 'manual_recovery', 'employer_review', 'kiosk')",
      "capture_channel IN ('phone', 'manual_recovery', 'employer_review', 'kiosk', 'system')"
    ],
    timekeeping_shift_exceptions_worker_report_check: [
      "authority_kind <> 'worker_report' OR (capture_channel IN ('phone', 'manual_recovery', 'kiosk') AND employer_consented = false)",
      "authority_kind <> 'worker_report' OR (capture_channel IN ('phone', 'manual_recovery', 'kiosk', 'system') AND employer_consented = false)"
    ],
    timekeeping_shift_exceptions_long_break_check: [
      "exception_type <> 'long_break_review' OR (capture_channel IN ('kiosk', 'phone', 'manual_recovery') " \
      "AND COALESCE(metadata ->> 'break_id', '') ~ '^[1-9][0-9]*$')",
      "exception_type <> 'long_break_review' OR (capture_channel IN ('kiosk', 'phone', 'manual_recovery', 'system') " \
      "AND COALESCE(metadata ->> 'break_id', '') ~ '^[1-9][0-9]*$')"
    ],
    timekeeping_shift_exceptions_actor_check: [
      "capture_channel = 'kiosk' OR actor_user_id IS NOT NULL",
      "capture_channel IN ('kiosk', 'system') OR actor_user_id IS NOT NULL"
    ]
  }.freeze

  def up
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      CHECKS.each { |name, (_before, after)| replace_check(name, after, allows_system: true) }
      add_check_constraint TABLE, SYSTEM_CHECK_SQL, name: SYSTEM_CHECK, validate: false unless check_exists?(SYSTEM_CHECK)
    end
    validate_checks!([ *CHECKS.keys, SYSTEM_CHECK ])
  end

  def down
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      # The table forces RLS; without this the check below would see no rows.
      execute "SET LOCAL row_security = off"
      # Taken before looking, so no such row can arrive in between.
      execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
      if select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE capture_channel = 'system')")
        raise ActiveRecord::IrreversibleMigration,
          "System long-break reviews must be retained. Roll back the application code and keep this migration."
      end

      remove_check_constraint TABLE, name: SYSTEM_CHECK if check_exists?(SYSTEM_CHECK)
      CHECKS.each { |name, (before, _after)| replace_check(name, before, allows_system: false) }
    end
    validate_checks!(CHECKS.keys)
  end

  private

  def check_exists?(name)
    select_value("SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = '#{TABLE}'::regclass AND conname = #{connection.quote(name.to_s)})")
  end

  def definition(name)
    select_value("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = '#{TABLE}'::regclass AND conname = #{connection.quote(name.to_s)}")
  end

  # Replaced only when it doesn't already say what this direction wants, so a rerun skips it.
  def replace_check(name, sql, allows_system:)
    current = definition(name)
    return if current && current.include?("'system'") == allows_system

    remove_check_constraint TABLE, name: name if current
    add_check_constraint TABLE, sql, name: name, validate: false
  end

  def validate_checks!(names)
    names.each do |name|
      transaction do
        execute "SET LOCAL lock_timeout = '5s'"
        execute "SET LOCAL row_security = off"
        validated = select_value("SELECT convalidated FROM pg_constraint WHERE conrelid = '#{TABLE}'::regclass AND conname = #{connection.quote(name.to_s)}")
        validate_check_constraint TABLE, name: name unless validated
      end
    end
  end
end
