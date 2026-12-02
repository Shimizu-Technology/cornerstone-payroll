# frozen_string_literal: true

# Digital W-4 slice W4-2b: enforces at most one automatic exempt lapse row per
# employee per calendar year so LapseExpiredW4ExemptionsJob (and W4-3's
# rejected-renewal lapse) is idempotent at the database level.
class AddW4ExemptLapseUniqueIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "idx_employee_w4_elections_one_lapse_per_year"

  def up
    invalid = select_value(<<~SQL)
      SELECT 1
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema()
        AND c.relname = #{connection.quote(INDEX_NAME)}
        AND NOT i.indisvalid
    SQL

    if invalid
      execute <<~SQL
        DROP INDEX CONCURRENTLY IF EXISTS #{INDEX_NAME}
      SQL
    end

    execute <<~SQL
      CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS #{INDEX_NAME}
      ON employee_w4_elections (employee_id, date_part('year'::text, effective_on))
      WHERE source = 'system_exempt_lapse'
    SQL
  end

  def down
    execute <<~SQL
      DROP INDEX CONCURRENTLY IF EXISTS #{INDEX_NAME}
    SQL
  end
end
