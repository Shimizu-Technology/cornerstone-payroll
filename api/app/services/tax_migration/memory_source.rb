# frozen_string_literal: true

module TaxMigration
  # A Source over an in-memory snapshot, deep-frozen on the way in so nothing
  # downstream can change the legacy rows it reads.
  class MemorySource < Source
    def initialize(tables)
      super()
      @tables = tables.to_h do |table, rows|
        [ known_table!(table), Array(rows).map { |row| deep_freeze(row.to_h.deep_stringify_keys) }.sort_by { |row| row.fetch("id") }.freeze ]
      end.freeze
    end

    def rows(table)
      @tables.fetch(known_table!(table), [].freeze)
    end

    def table?(table)
      @tables.key?(known_table!(table))
    end

    private

    def deep_freeze(value)
      case value
      when Hash then value.transform_values { |item| deep_freeze(item) }.freeze
      when Array then value.map { |item| deep_freeze(item) }.freeze
      when String then value.dup.freeze
      else value.freeze
      end
    end
  end
end
