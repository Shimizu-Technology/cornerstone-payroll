# frozen_string_literal: true

require_relative "support/timekeeping_period_lock_guards"

# Who made a time-lock change, recorded when it was made (W-D): the
# Cornerstone firm ("cornerstone") or the client company's own team
# ("your_team"). Client managers see names and reasons only for their own
# team's changes, so this must not be read from the actor's current role or
# assignments: a staff login that later becomes a client would expose the
# firm's notes, and a removed assignment would relabel the team's changes.
#
# Additive and nullable: a missing kind reads as "cornerstone", so old code
# and any row the backfill can't place stay hidden from clients. The backfill
# classifies existing rows from current roles once; only demo and QA
# companies use time locks or the cutoff so far. A lock's recorded kind then
# joins its other immutable facts in the lifecycle guard, whose row trigger
# is paused only for that one backfill (unlocked locks are otherwise
# immutable).
class RecordTimeLockActorKinds < ActiveRecord::Migration[8.1]
  LOCKS = :timekeeping_period_locks
  EVENTS = :timekeeping_cutoff_events
  KINDS = "('cornerstone', 'your_team')"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column LOCKS, :locked_by_kind, :string
    add_column LOCKS, :unlocked_by_kind, :string
    add_column EVENTS, :actor_kind, :string
    add_check_constraint LOCKS, "locked_by_kind IS NULL OR locked_by_kind IN #{KINDS}", name: :tk_period_locks_locked_by_kind_check
    add_check_constraint LOCKS, "unlocked_by_kind IS NULL OR unlocked_by_kind IN #{KINDS}", name: :tk_period_locks_unlocked_by_kind_check
    add_check_constraint EVENTS, "actor_kind IS NULL OR actor_kind IN #{KINDS}", name: :tk_cutoff_events_actor_kind_check

    execute "SET LOCAL row_security = off"
    execute "ALTER TABLE #{LOCKS} DISABLE TRIGGER timekeeping_period_locks_lifecycle"
    execute <<~SQL.squish
      UPDATE #{LOCKS} SET locked_by_kind = #{kind_sql(LOCKS, :locked_by_user_id)}
    SQL
    execute <<~SQL.squish
      UPDATE #{LOCKS} SET unlocked_by_kind = #{kind_sql(LOCKS, :unlocked_by_user_id)} WHERE unlocked_by_user_id IS NOT NULL
    SQL
    execute "ALTER TABLE #{LOCKS} ENABLE TRIGGER timekeeping_period_locks_lifecycle"
    execute TimekeepingPeriodLockGuards.schema_sql(with_actor_kinds: true)
    execute <<~SQL.squish
      UPDATE #{EVENTS} SET actor_kind = #{kind_sql(EVENTS, :actor_user_id)}
    SQL
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TimekeepingPeriodLockGuards.schema_sql
    remove_column EVENTS, :actor_kind
    remove_column LOCKS, :unlocked_by_kind
    remove_column LOCKS, :locked_by_kind
  end

  private

  # "your_team" for a client login of the row's company (its home company or
  # an assignment to it), else "cornerstone". User role 4 is client.
  def kind_sql(table, user_column)
    <<~SQL.squish
      CASE WHEN EXISTS (
        SELECT 1 FROM users u
        WHERE u.id = #{table}.#{user_column} AND u.role = 4
          AND (u.company_id = #{table}.company_id
            OR EXISTS (SELECT 1 FROM company_assignments a WHERE a.user_id = u.id AND a.company_id = #{table}.company_id))
      ) THEN 'your_team' ELSE 'cornerstone' END
    SQL
  end
end
