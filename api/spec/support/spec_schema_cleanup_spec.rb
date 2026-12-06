# frozen_string_literal: true

require "rails_helper"

RSpec.describe SpecSchemaCleanup do
  self.use_transactional_tests = false

  describe ".drop_schema_cascade!" do
    let(:schema) { "spec_schema_cleanup_#{SecureRandom.hex(6)}" }

    it "drops tables in autocommitted batches with CASCADE and removes the schema" do
      table_count = described_class::TABLE_DROP_BATCH_SIZE + 5
      expected_batches = (table_count.to_f / described_class::TABLE_DROP_BATCH_SIZE).ceil

      ApplicationRecord.with_connection do |connection|
        expect(connection.open_transactions).to eq(0)
        quoted_schema = connection.quote_table_name(schema)
        connection.execute("CREATE SCHEMA #{quoted_schema}")

        1.upto(table_count) do |index|
          table = format("batch_table_%02d", index)
          if index == 1
            connection.execute("CREATE TABLE #{quoted_schema}.#{table} (id bigint PRIMARY KEY)")
          else
            parent = format("batch_table_%02d", index - 1)
            connection.execute(<<~SQL.squish)
              CREATE TABLE #{quoted_schema}.#{table} (
                id bigint PRIMARY KEY,
                parent_id bigint REFERENCES #{quoted_schema}.#{parent}(id)
              )
            SQL
          end
        end

        executed_sql = []
        open_tx_during_drops = []
        allow(connection).to receive(:execute).and_wrap_original do |original, sql, *args, **kwargs|
          executed_sql << sql
          open_tx_during_drops << connection.open_transactions if sql.start_with?("DROP ")
          original.call(sql, *args, **kwargs)
        end

        described_class.drop_schema_cascade!(connection, schema)

        drop_table_statements = executed_sql.select { |sql| sql.start_with?("DROP TABLE IF EXISTS ") }
        drop_schema_statements = executed_sql.select { |sql| sql.start_with?("DROP SCHEMA IF EXISTS ") }

        expect(drop_table_statements.size).to eq(expected_batches)
        expect(drop_table_statements).to all(end_with(" CASCADE"))
        expect(drop_schema_statements).to eq([ "DROP SCHEMA IF EXISTS #{quoted_schema} CASCADE" ])
        expect(open_tx_during_drops).to all(eq(0))

        remaining_tables = connection.select_values(
          "SELECT tablename FROM pg_tables WHERE schemaname = #{connection.quote(schema)}"
        )
        remaining_namespaces = connection.select_values(
          "SELECT nspname FROM pg_namespace WHERE nspname = #{connection.quote(schema)}"
        )
        expect(remaining_tables).to be_empty
        expect(remaining_namespaces).to be_empty
      ensure
        described_class.drop_schema_cascade!(connection, schema)
      end
    end

    it "is idempotent for an already-dropped or blank schema" do
      ApplicationRecord.with_connection do |connection|
        expect { described_class.drop_schema_cascade!(connection, schema) }.not_to raise_error

        blank_connection = instance_double(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter)
        expect(blank_connection).not_to receive(:execute)
        expect(blank_connection).not_to receive(:select_values)
        described_class.drop_schema_cascade!(blank_connection, nil)
        described_class.drop_schema_cascade!(blank_connection, "")
        described_class.drop_schema_cascade!(blank_connection, "   ")
      end
    end
  end
end
