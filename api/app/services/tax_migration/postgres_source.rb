# frozen_string_literal: true

require "pg"

module TaxMigration
  # A Source over a restored cornerstone-tax PostgreSQL snapshot, for the
  # p4.07 rehearsal (#999). The session is read-only before the first row is
  # read (every transaction READ ONLY, with a statement timeout), so nothing
  # here can write to the snapshot even by mistake.
  #
  # Rows come back as MemorySource hands them over: frozen Hashes with String
  # keys, in id order, with PostgreSQL's types decoded to Ruby's (Integer,
  # true/false, Date, UTC Time, BigDecimal, JSON as Hashes and Arrays,
  # integer arrays as Arrays). A time of day, which only the timekeeping
  # tables carry and nothing here reads, stays its "HH:MM:SS" text.
  #
  # A table is read once and cached. Only Source::TABLES are ever named in
  # SQL. A snapshot without one of the timekeeping tables answers no rows for
  # it; one without a migrated table fails. Errors name the table and the
  # PostgreSQL error class only, never a row value or the connection URL.
  #
  #   TaxMigration::PostgresSource.open(ENV.fetch("LEGACY_TAX_DATABASE_URL")) { |source| ... }
  class PostgresSource < Source
    DEFAULT_STATEMENT_TIMEOUT_MS = 30_000
    SESSION = [
      "SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY",
      "SET default_transaction_read_only = on",
      "SET TIME ZONE 'UTC'",
      "SET DateStyle = 'ISO, MDY'"
    ].freeze

    # Connects, yields the source and always closes the connection.
    def self.open(database_url, statement_timeout_ms: DEFAULT_STATEMENT_TIMEOUT_MS)
      raise ArgumentError, "A cornerstone-tax snapshot database URL is required" if database_url.to_s.strip.empty?

      connection = begin
        PG.connect(database_url.to_s)
      rescue PG::Error => error
        raise SourceError, "Couldn't connect to the cornerstone-tax snapshot (#{error.class.name})", cause: nil
      end
      begin
        yield new(connection, statement_timeout_ms: statement_timeout_ms)
      ensure
        connection.close unless connection.finished?
      end
    end

    def initialize(connection, statement_timeout_ms: DEFAULT_STATEMENT_TIMEOUT_MS)
      super()
      raise ArgumentError, "A PG::Connection is required" unless connection.is_a?(PG::Connection)

      timeout = statement_timeout_ms.is_a?(String) && statement_timeout_ms.match?(/\A\d+\z/) ? Integer(statement_timeout_ms, 10) : statement_timeout_ms
      raise ArgumentError, "statement_timeout_ms must be a positive whole number" unless timeout.is_a?(Integer) && timeout.positive?

      @connection = connection
      @rows = {}
      read_only!(timeout)
      @type_map = type_map
    end

    def rows(table)
      table = known_table!(table)
      @rows[table] ||= load(table)
    end

    def table?(table)
      exists?(known_table!(table))
    rescue PG::Error => error
      raise SourceError, "cornerstone-tax snapshot check for #{table} failed (#{error.class.name})", cause: nil
    end

    def inspect
      "#<#{self.class.name} connection=[FILTERED]>"
    end
    alias to_s inspect

    private

    # Fails closed unless the session ends up read-only. A connection still
    # inside a transaction would keep that transaction writable.
    def read_only!(timeout)
      raise SourceError, "The cornerstone-tax snapshot connection must be idle" unless @connection.transaction_status == PG::PQTRANS_IDLE

      (SESSION + [ "SET statement_timeout = #{timeout}" ]).each { |sql| @connection.exec(sql) }
      unless @connection.exec("SHOW transaction_read_only").getvalue(0, 0) == "on" &&
          @connection.exec("SHOW default_transaction_read_only").getvalue(0, 0) == "on"
        raise SourceError, "The cornerstone-tax snapshot session isn't read-only"
      end
    rescue PG::Error => error
      raise SourceError, "Couldn't make the cornerstone-tax snapshot session read-only (#{error.class.name})", cause: nil
    end

    # Rails writes datetime columns as UTC timestamps without a zone, so
    # they decode as UTC (pg's default reads them as local time). A type
    # with no decoder stays text, without pg's stderr warning.
    def type_map
      registry = PG::BasicTypeRegistry.new.register_default_types
      registry.register_type(0, "timestamp", PG::TextEncoder::TimestampUtc, PG::TextDecoder::TimestampUtc)
      map = PG::BasicTypeMapForResults.new(@connection, registry: registry)
      map.default_type_map = PG::TypeMapAllStrings.new
      map
    rescue PG::Error => error
      raise SourceError, "Couldn't read the cornerstone-tax snapshot's types (#{error.class.name})", cause: nil
    end

    def load(table)
      unless exists?(table)
        return [].freeze if TIMEKEEPING_TABLES.include?(table)

        raise SourceError, "The cornerstone-tax snapshot has no #{table} table"
      end

      result = @connection.exec("SELECT * FROM #{PG::Connection.quote_ident(table)} ORDER BY id ASC")
      result.type_map = @type_map
      result.to_a.map { |row| deep_freeze(row) }.freeze
    rescue PG::Error, JSON::ParserError => error
      raise SourceError, "cornerstone-tax snapshot read of #{table} failed (#{error.class.name})", cause: nil
    end

    def exists?(table)
      @connection.exec_params("SELECT to_regclass($1) IS NOT NULL", [ PG::Connection.quote_ident(table) ]).getvalue(0, 0) == "t"
    end

    def deep_freeze(value)
      case value
      when Hash then value.to_h { |key, item| [ key.to_s.dup.freeze, deep_freeze(item) ] }.freeze
      when Array then value.map { |item| deep_freeze(item) }.freeze
      when String then value.dup.freeze
      else value.freeze
      end
    end
  end
end
