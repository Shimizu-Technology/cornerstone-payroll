# frozen_string_literal: true

# M4.5 p2.01 (C-01): one files_due and one approval_due reminder per company
# pay cycle, whether or not the cycle's pay period existed when it was sent.
# Built concurrently so reminder writes never wait on it.
class IndexPayrollReminderLogCycles < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  LOCK_TIMEOUT = "5s"
  INDEX_NAME = "idx_reminder_logs_cycle_unique"

  def up
    with_session_lock_timeout do
      remove_index :payroll_reminder_logs, name: INDEX_NAME, algorithm: :concurrently, if_exists: true if invalid_index?
      add_index :payroll_reminder_logs, %i[company_id reminder_type cycle_start_date cycle_end_date],
        unique: true, name: INDEX_NAME, algorithm: :concurrently, if_not_exists: true,
        where: "reminder_type IN ('files_due', 'approval_due') AND cycle_start_date IS NOT NULL AND cycle_end_date IS NOT NULL"
    end
  end

  def down
    with_session_lock_timeout do
      remove_index :payroll_reminder_logs, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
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
        AND c.relname = #{connection.quote(INDEX_NAME)}
        AND NOT i.indisvalid
    SQL
  end
end
