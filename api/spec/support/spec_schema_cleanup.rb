# frozen_string_literal: true

module SpecSchemaCleanup
  TABLE_DROP_BATCH_SIZE = 25

  # Dropping a temporary schema populated with the full primary db/schema.rb
  # in one `DROP SCHEMA ... CASCADE` statement acquires locks on every table,
  # index, sequence, toast relation, and foreign key at once, exceeding
  # Postgres's default `max_locks_per_transaction` (64) once the schema grows
  # past ~277 tables (especially across parallel CI workers). Drop tables in
  # small autocommitted batches first so each statement stays far below the
  # shared lock-table ceiling, then drop the remaining empty schema.
  def self.drop_schema_cascade!(connection, schema)
    return if schema.blank?

    quoted_schema = connection.quote_table_name(schema)
    tables = connection.select_values(<<~SQL.squish)
      SELECT tablename FROM pg_tables WHERE schemaname = #{connection.quote(schema)} ORDER BY tablename
    SQL

    tables.each_slice(TABLE_DROP_BATCH_SIZE) do |batch|
      targets = batch.map { |table| "#{quoted_schema}.#{connection.quote_table_name(table)}" }.join(", ")
      connection.execute("DROP TABLE IF EXISTS #{targets} CASCADE")
    end

    connection.execute("DROP SCHEMA IF EXISTS #{quoted_schema} CASCADE")
  end
end
