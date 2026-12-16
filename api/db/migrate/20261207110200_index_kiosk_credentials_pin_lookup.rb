# frozen_string_literal: true

require_relative "support/timekeeping_kiosk_guards"

# One active PIN per digest within a key version (p1.08 B2, spec 6.2 and 8.1
# M2b). Cross-version uniqueness is checked at assignment under the company's
# kiosk advisory lock. Built concurrently on the existing credentials table,
# so the migration runs outside a transaction and can be repeated.
class IndexKioskCredentialsPinLookup < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :timekeeping_kiosk_worker_credentials
  INDEX = :idx_tk_kiosk_creds_pin_lookup
  LOCK_TIMEOUT = "5s"

  def up
    with_session_lock_timeout do
      # An interrupted concurrent build leaves an invalid index; rebuild it.
      remove_index TABLE, name: INDEX, algorithm: :concurrently, if_exists: true if invalid_index?
      add_index TABLE, %i[company_id pin_lookup_key_version pin_lookup_digest],
        unique: true, where: "status = 'active' AND pin_lookup_digest IS NOT NULL",
        name: INDEX, algorithm: :concurrently, if_not_exists: true
    end
  end

  def down
    # LOCK TABLE in the guard needs a transaction block (spec 8.0), and a
    # concurrent index drop can't run inside one, so the guard commits first.
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection)
    end
    with_session_lock_timeout do
      remove_index TABLE, name: INDEX, algorithm: :concurrently, if_exists: true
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

  def invalid_index?
    select_value(<<~SQL).present?
      SELECT 1
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema()
        AND c.relname = #{connection.quote(INDEX.to_s)}
        AND NOT i.indisvalid
    SQL
  end
end
