# frozen_string_literal: true

require "rails_helper"

# p4.07 (#999): the read-only PostgreSQL snapshot Source. Each example builds
# a throwaway schema of real tables in the test database (a temporary table
# would take INSERTs even in a read-only session) and reads it through a
# second connection whose search_path is only that schema.
RSpec.describe TaxMigration::PostgresSource do
  let(:schema) { "tax_snapshot_spec_#{SecureRandom.hex(4)}" }
  let(:params) do
    ActiveRecord::Base.connection.raw_connection.conninfo_hash.slice(:host, :port, :dbname, :user, :password)
      .reject { |_, value| value.to_s.empty? }
  end
  let(:connections) { [] }
  let(:admin) { PG.connect(params).tap { |connection| connection.exec("SET client_min_messages = warning") } }

  before do
    admin.exec("CREATE SCHEMA #{schema}")
    admin.exec(<<~SQL)
      CREATE TABLE #{schema}.settings (
        id bigint PRIMARY KEY, position integer, enabled boolean, effective_on date, created_at timestamp(6),
        reviewed_at timestamptz, rate numeric(8, 2), payload json, details jsonb, task_ids integer[], grant_ids bigint[],
        key varchar, value text, starts_at time
      );
      INSERT INTO #{schema}.settings VALUES
        (2, 7, true, '2026-01-15', '2026-01-15 09:00:00.123456', '2026-01-15 09:00:00+10', 12.34,
         '{"items": [1, {"label": "a", "none": null}]}', '{"nested": {"flag": true}}', '{3,1}', '{9007199254740993}',
         'firm_name', 'Example Firm', '09:30:00'),
        (1, NULL, false, NULL, NULL, NULL, NULL, NULL, NULL, '{}', '{}', NULL, NULL, NULL);
    SQL
  end

  after do
    connections.each { |connection| connection.close unless connection.finished? }
    admin.exec("DROP SCHEMA IF EXISTS #{schema} CASCADE")
    admin.close
  end

  def snapshot_connection
    PG.connect(params.merge(options: "-c search_path=#{schema}")).tap { |connection| connections << connection }
  end

  def source(**options)
    described_class.new(snapshot_connection, **options)
  end

  it "reads rows in id order with PostgreSQL types decoded the way MemorySource holds them" do
    rows = source.rows("settings")

    expected = [
      { "id" => 1, "position" => nil, "enabled" => false, "effective_on" => nil, "created_at" => nil, "reviewed_at" => nil,
        "rate" => nil, "payload" => nil, "details" => nil, "task_ids" => [], "grant_ids" => [], "key" => nil, "value" => nil,
        "starts_at" => nil },
      { "id" => 2, "position" => 7, "enabled" => true, "effective_on" => Date.new(2026, 1, 15),
        "created_at" => Time.utc(2026, 1, 15, 9, 0, Rational(123_456, 1_000_000)), "reviewed_at" => Time.utc(2026, 1, 14, 23),
        "rate" => BigDecimal("12.34"), "payload" => { "items" => [ 1, { "label" => "a", "none" => nil } ] },
        "details" => { "nested" => { "flag" => true } }, "task_ids" => [ 3, 1 ], "grant_ids" => [ 9_007_199_254_740_993 ],
        "key" => "firm_name", "value" => "Example Firm", "starts_at" => "09:30:00" }
    ]
    expect(rows).to eq(expected)
    expect(rows).to eq(TaxMigration::MemorySource.new("settings" => expected.reverse).rows("settings"))
    expect(rows.last["created_at"]).to be_utc
    expect(rows.last["rate"]).to be_a(BigDecimal).and(eq(BigDecimal("12.34")))
    expect(rows.last.values_at("id", "grant_ids")).to all(satisfy { |value| Array(value).all?(Integer) })
  end

  it "deep-freezes rows with String keys, reads each table once, and answers find and count" do
    snapshot = source
    rows = snapshot.rows("settings")

    expect(rows).to be_frozen
    expect(rows).to all(be_frozen)
    expect(rows.flat_map(&:keys)).to all(be_a(String).and(be_frozen))
    expect(rows.last.dig("payload", "items")).to be_frozen
    expect(rows.last.dig("payload", "items", 1)).to be_frozen
    expect(rows.last["value"]).to be_frozen
    expect { rows.last["value"] << "x" }.to raise_error(FrozenError)

    expect(snapshot.rows(:settings)).to equal(rows)
    expect(snapshot.find("settings", "2")["key"]).to eq("firm_name")
    expect(snapshot.find("settings", 3)).to be_nil
    expect(snapshot.count("settings")).to eq(2)
  end

  it "makes the session read-only with a statement timeout before reading" do
    connection = snapshot_connection
    described_class.new(connection)

    expect(connection.exec("SHOW default_transaction_read_only").getvalue(0, 0)).to eq("on")
    expect(connection.exec("SHOW transaction_read_only").getvalue(0, 0)).to eq("on")
    expect(connection.exec("SHOW statement_timeout").getvalue(0, 0)).to eq("30s")
    expect { connection.exec("INSERT INTO settings (id) VALUES (3)") }.to raise_error(PG::ReadOnlySqlTransaction)
    expect { connection.exec("UPDATE settings SET key = 'changed'") }.to raise_error(PG::ReadOnlySqlTransaction)
    expect { connection.exec("CREATE TABLE clients (id bigint)") }.to raise_error(PG::ReadOnlySqlTransaction)
    expect(admin.exec("SELECT count(*) FROM #{schema}.settings WHERE key = 'changed'").getvalue(0, 0)).to eq("0")

    timed = snapshot_connection
    described_class.new(timed, statement_timeout_ms: 1_500)
    expect(timed.exec("SHOW statement_timeout").getvalue(0, 0)).to eq("1500ms")
    from_text = snapshot_connection
    described_class.new(from_text, statement_timeout_ms: "2500")
    expect(from_text.exec("SHOW statement_timeout").getvalue(0, 0)).to eq("2500ms")
  end

  it "refuses a bad timeout, a connection that isn't one, and a connection still in a transaction" do
    [ 0, -1, 1.5, 30_000.0, "1.5", "soon", "", nil ].each do |timeout|
      expect { source(statement_timeout_ms: timeout) }.to raise_error(ArgumentError, /positive whole number/)
    end
    expect { described_class.new(Object.new) }.to raise_error(ArgumentError, /PG::Connection/)

    busy = snapshot_connection
    busy.exec("BEGIN")
    expect { described_class.new(busy) }.to raise_error(TaxMigration::SourceError, /must be idle/)
  end

  it "names only Source::TABLES in SQL" do
    snapshot = source
    %w[schema_migrations pg_class settings;DROP].each do |table|
      expect { snapshot.rows(table) }.to raise_error(TaxMigration::SourceError, /Unknown cornerstone-tax table/)
    end
  end

  it "answers no rows for a missing timekeeping table and fails for a missing migrated table" do
    snapshot = source

    expect(snapshot.rows("time_entries")).to eq([])
    expect(snapshot.rows("time_entries")).to be_frozen
    expect { snapshot.rows("clients") }.to raise_error(TaxMigration::SourceError, "The cornerstone-tax snapshot has no clients table")
  end

  it "says whether the snapshot has a table, empty or not, and names only Source::TABLES" do
    admin.exec("CREATE TABLE #{schema}.time_entry_breaks (id bigint PRIMARY KEY)")
    snapshot = source

    expect(snapshot.table?("settings")).to be(true)
    expect(snapshot.table?("time_entry_breaks")).to be(true)
    expect(snapshot.rows("time_entry_breaks")).to eq([])
    expect(snapshot.table?("time_entries")).to be(false)
    expect { snapshot.table?("schema_migrations") }.to raise_error(TaxMigration::SourceError, /Unknown cornerstone-tax table/)
  end

  it "wraps a PostgreSQL error without its message, the row value or the cause" do
    admin.exec("CREATE VIEW #{schema}.clients AS SELECT 1::bigint AS id, CAST(s AS integer) AS n FROM (VALUES ('synthetic-secret-4417')) v(s)")

    error = begin
      source.rows("clients")
    rescue TaxMigration::SourceError => raised
      raised
    end

    expect(error.message).to eq("cornerstone-tax snapshot read of clients failed (PG::InvalidTextRepresentation)")
    expect(error.cause).to be_nil
    expect(error.full_message).not_to include("synthetic-secret-4417")
  end

  it "keeps the connection out of inspect and to_s" do
    snapshot = source

    [ snapshot.inspect, snapshot.to_s ].each do |text|
      expect(text).to eq("#<TaxMigration::PostgresSource connection=[FILTERED]>")
      expect(text).not_to include(params[:dbname].to_s)
    end
  end

  describe ".open" do
    it "yields a read-only source and closes the connection afterwards, even when the block raises" do
      connection = snapshot_connection
      failing = snapshot_connection
      allow(PG).to receive(:connect).with("postgres://snapshot.invalid/tax").and_return(connection, failing)

      rows = described_class.open("postgres://snapshot.invalid/tax") { |snapshot| snapshot.rows("settings") }
      expect(rows.map { |row| row["id"] }).to eq([ 1, 2 ])
      expect(connection).to be_finished

      expect { described_class.open("postgres://snapshot.invalid/tax") { raise "stop" } }.to raise_error(RuntimeError, "stop")
      expect(failing).to be_finished
    end

    it "refuses a blank URL and wraps a failed connection without the URL" do
      [ nil, "", "  " ].each do |url|
        expect { described_class.open(url) { raise "never yields" } }.to raise_error(ArgumentError, /URL is required/)
      end

      url = "postgresql://spec-user:spec-password-0001@127.0.0.1:1/tax_snapshot_missing?connect_timeout=2"
      error = begin
        described_class.open(url) { raise "never yields" }
      rescue TaxMigration::SourceError => raised
        raised
      end
      expect(error.message).to eq("Couldn't connect to the cornerstone-tax snapshot (PG::ConnectionBad)")
      expect(error.cause).to be_nil
      expect(error.full_message).not_to include("spec-password-0001", "spec-user", "tax_snapshot_missing")
    end
  end
end
