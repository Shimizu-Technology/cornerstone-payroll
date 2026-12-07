# frozen_string_literal: true

# Kiosk delivery indexes (p1.08 B4b, spec 8.1 M8a), built concurrently on two
# tables that already hold rows, so the migration runs outside a transaction
# and can be repeated.
#
# - (id, company_id) on clock actions, which M8b's composite foreign key from
#   an intent to the action it committed needs [R4-B1c].
# - The grant digest: closing a session nulls its token digest, so the grant
#   is the only key left to find it by. Unique, so a lookup returns one row.
class IndexKioskIntentReferences < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  LOCK_TIMEOUT = "5s"
  INDEXES = [
    [ :timekeeping_clock_actions, %i[id company_id], { unique: true }, :idx_timekeeping_clock_actions_tenant_key ],
    [ :timekeeping_kiosk_sessions, :commit_grant_digest, { unique: true, where: "commit_grant_digest IS NOT NULL" },
      :idx_tk_kiosk_sessions_commit_grant_digest ]
  ].freeze

  def up
    with_session_lock_timeout do
      INDEXES.each do |table, columns, options, name|
        # An interrupted concurrent build leaves an invalid index; rebuild it.
        remove_index table, name: name, algorithm: :concurrently, if_exists: true if invalid_index?(name)
        add_index table, columns, **options, name: name, algorithm: :concurrently, if_not_exists: true
      end
    end
  end

  # Reads no rows, so it needs no guard. M8b's down, which runs first, drops
  # the foreign key that depends on the clock-action index.
  def down
    with_session_lock_timeout do
      INDEXES.reverse_each do |table, _columns, _options, name|
        remove_index table, name: name, algorithm: :concurrently, if_exists: true
      end
    end
  end

  private

  # CONCURRENTLY runs outside a transaction, so SET LOCAL would have no effect.
  def with_session_lock_timeout
    previous = select_value("SHOW lock_timeout")
    execute "SET lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
    yield
  ensure
    execute "SET lock_timeout = #{connection.quote(previous || '0')}"
  end

  def invalid_index?(name)
    select_value(<<~SQL).present?
      SELECT 1
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema()
        AND c.relname = #{connection.quote(name.to_s)}
        AND NOT i.indisvalid
    SQL
  end
end
