# frozen_string_literal: true

# Certified payroll CP-1.3a: the indexes on the two existing tables that
# 20261214120000 gave new columns. payroll_items is large, so both are built
# concurrently, outside a transaction, under a short session lock timeout. An
# interrupted build leaves an invalid index, which a rerun rebuilds. Rolling
# back keeps them; see #down.
class IndexCertifiedPayrollColumns < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  LOCK_TIMEOUT = "5s"
  INDEXES = [
    [ :payroll_items, :certified_calculated_switch_id, "idx_payroll_items_certified_switch", "certified_calculated_switch_id IS NOT NULL" ],
    [ :certified_payroll_time_entries, %i[employee_wage_rate_id employee_id], "idx_certified_payroll_time_entries_wage_rate",
      "employee_wage_rate_id IS NOT NULL" ]
  ].freeze

  def up
    with_session_lock_timeout do
      INDEXES.each do |table, columns, name, predicate|
        remove_index table, name: name, algorithm: :concurrently, if_exists: true if invalid_index?(name)
        add_index table, columns, where: predicate, name: name, algorithm: :concurrently, if_not_exists: true
      end
    end
  end

  # The indexes stay until 20261214120000's rollback, whose retention check
  # uses them before it takes its exclusive lock; they go with their columns
  # there (review round 2, GPT 3).
  def down; end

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
        AND c.relname = #{connection.quote(name)}
        AND NOT i.indisvalid
    SQL
  end
end
