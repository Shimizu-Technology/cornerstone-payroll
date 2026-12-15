# frozen_string_literal: true

# The kiosk device index on breaks (p1.08 B3, spec 8.1 M4b). timekeeping_breaks
# already has rows, so the index is built concurrently, outside a transaction,
# and the migration can be repeated after an interrupted run [R4-N3].
class IndexKioskBreaksDevice < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TABLE = :timekeeping_breaks
  INDEX = :idx_timekeeping_breaks_kiosk_device
  LOCK_TIMEOUT = "5s"

  def up
    with_session_lock_timeout do
      # An interrupted concurrent build leaves an invalid index; rebuild it.
      remove_index TABLE, name: INDEX, algorithm: :concurrently, if_exists: true if invalid_index?
      add_index TABLE, %i[company_id kiosk_device_id], where: "kiosk_device_id IS NOT NULL",
        name: INDEX, algorithm: :concurrently, if_not_exists: true
    end
  end

  def down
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
