# frozen_string_literal: true

# A manager can lock every time clock at once (AP-2, AIRE parity). The lock
# is a company_pause lock event with trigger 'manager_lock' that only a
# manager can lift (requires_manager, no end time). Unlike the automatic
# wrong-PIN pauses it names the manager who locked and must carry a short
# reason, so:
# - the trigger check gains 'manager_lock';
# - the actor check lets a manager lock (and only it, besides an unlock) name
#   a user, so every automatic wrong-PIN row still has none;
# - a new check pins a manager lock to that one shape, actor and non-blank
#   reason required;
# - a nullable reason column, allowed only on a manager lock.
#
# Each changed check is added NOT VALID in a brief transaction and validated
# in its own (SHARE UPDATE EXCLUSIVE, so writers keep working), each step
# under a 5s lock_timeout with row security off, and skipped when a rerun
# after an interruption finds it already done. Rolling back refuses while any
# manager lock exists (the table is append-only, so one can't be removed).
#
# Zero new tables, so the RLS table count is unchanged.
class AllowManagerKioskLockAll < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :timekeeping_kiosk_lock_events
  TRIGGER_CHECK = "tk_kiosk_lock_events_trigger_check"
  ACTOR_CHECK = "tk_kiosk_lock_events_actor_only_unlock_check"
  MANAGER_LOCK_CHECK = "tk_kiosk_lock_events_manager_lock_check"
  REASON_CHECK = "tk_kiosk_lock_events_reason_check"
  AUTOMATIC_TRIGGERS = %w[hourly_device daily_device hourly_company daily_company repeat_pause].freeze
  NARROW_TRIGGER_EXPR = "trigger IS NULL OR trigger IN (#{AUTOMATIC_TRIGGERS.map { |t| "'#{t}'" }.join(', ')})".freeze
  WIDE_TRIGGER_EXPR = "trigger IS NULL OR trigger IN (#{(AUTOMATIC_TRIGGERS + [ 'manager_lock' ]).map { |t| "'#{t}'" }.join(', ')})".freeze
  NARROW_ACTOR_EXPR = "kind = 'unlock' OR actor_user_id IS NULL"
  # IS NOT DISTINCT FROM, so a row with no trigger (a failure, an unlock)
  # never passes on a NULL comparison.
  WIDE_ACTOR_EXPR = "kind = 'unlock' OR trigger IS NOT DISTINCT FROM 'manager_lock' OR actor_user_id IS NULL"
  MANAGER_LOCK_EXPR = "trigger IS DISTINCT FROM 'manager_lock' OR (kind = 'company_pause' AND scope = 'company' " \
    "AND requires_manager = true AND paused_until IS NULL AND kiosk_device_id IS NULL AND actor_user_id IS NOT NULL " \
    "AND reason IS NOT NULL AND char_length(btrim(reason)) >= 1 AND char_length(reason) <= 1000)"
  REASON_EXPR = "reason IS NULL OR (trigger IS NOT DISTINCT FROM 'manager_lock' AND char_length(btrim(reason)) >= 1 " \
    "AND char_length(reason) <= 1000)"
  REFUSAL = "Cannot remove manager kiosk locks while a manager_lock event exists."

  def up
    locked_step { add_column TABLE, :reason, :text unless column_exists?(TABLE, :reason) }
    locked_step do
      unless check_exists?(MANAGER_LOCK_CHECK)
        remove_check_constraint TABLE, name: TRIGGER_CHECK if check_exists?(TRIGGER_CHECK)
        add_check_constraint TABLE, WIDE_TRIGGER_EXPR, name: TRIGGER_CHECK, validate: false
        remove_check_constraint TABLE, name: ACTOR_CHECK if check_exists?(ACTOR_CHECK)
        add_check_constraint TABLE, WIDE_ACTOR_EXPR, name: ACTOR_CHECK, validate: false
        add_check_constraint TABLE, REASON_EXPR, name: REASON_CHECK, validate: false unless check_exists?(REASON_CHECK)
        add_check_constraint TABLE, MANAGER_LOCK_EXPR, name: MANAGER_LOCK_CHECK, validate: false
      end
    end
    [ TRIGGER_CHECK, ACTOR_CHECK, REASON_CHECK, MANAGER_LOCK_CHECK ].each do |name|
      locked_step { validate_check_constraint TABLE, name: name unless validated?(name) }
    end
  end

  def down
    locked_step do
      # Blocks new lock events until this transaction ends, so no manager lock
      # can slip in between the check and the narrowing below.
      execute "LOCK TABLE #{TABLE} IN SHARE ROW EXCLUSIVE MODE"
      raise ActiveRecord::IrreversibleMigration, REFUSAL if connection.select_value(
        "SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE trigger = 'manager_lock' OR reason IS NOT NULL)"
      )

      remove_check_constraint TABLE, name: MANAGER_LOCK_CHECK if check_exists?(MANAGER_LOCK_CHECK)
      remove_check_constraint TABLE, name: REASON_CHECK if check_exists?(REASON_CHECK)
      remove_check_constraint TABLE, name: ACTOR_CHECK if check_exists?(ACTOR_CHECK)
      add_check_constraint TABLE, NARROW_ACTOR_EXPR, name: ACTOR_CHECK
      remove_check_constraint TABLE, name: TRIGGER_CHECK if check_exists?(TRIGGER_CHECK)
      add_check_constraint TABLE, NARROW_TRIGGER_EXPR, name: TRIGGER_CHECK
      remove_column TABLE, :reason if column_exists?(TABLE, :reason)
    end
  end

  private

  def locked_step
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      yield
    end
  end

  def check_exists?(name)
    connection.select_value(<<~SQL.squish)
      SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = '#{TABLE}'::regclass AND conname = #{connection.quote(name)})
    SQL
  end

  def validated?(name)
    connection.select_value(<<~SQL.squish) == true
      SELECT convalidated FROM pg_constraint WHERE conrelid = '#{TABLE}'::regclass AND conname = #{connection.quote(name)}
    SQL
  end
end
