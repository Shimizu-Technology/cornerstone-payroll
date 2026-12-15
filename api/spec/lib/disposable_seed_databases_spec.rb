# frozen_string_literal: true

require "rails_helper"
require "open3"

# The seed specs' disposable databases: only what a session created is ever
# dropped, and only after the same server is checked again.
RSpec.describe DisposableSeedDatabases do
  let(:statements) { [] }
  let(:connection) do
    double("PG::Connection").tap do |fake|
      allow(fake).to receive(:quote_ident) { |name| %("#{name}") }
      allow(fake).to receive(:exec) do |sql|
        statements << sql
        raise PG::DuplicateDatabase, "database already exists" if sql.start_with?("CREATE") && @fail_create&.call(sql)
      end
    end
  end

  before { allow(described_class).to receive(:maintenance).and_yield(connection) }

  it "drops nothing when the first creation fails (a name collision)" do
    @fail_create = ->(_sql) { true }
    expect { described_class.with_databases("old", "new") { raise "not reached" } }.to raise_error(PG::DuplicateDatabase)
    expect(statements.grep(/DROP/)).to eq([])
  end

  it "drops only the databases it created when a later creation fails" do
    @fail_create = ->(sql) { sql.include?("_new") }
    expect { described_class.with_databases("old", "new") { raise "not reached" } }.to raise_error(PG::DuplicateDatabase)
    expect(statements.grep(/DROP/)).to eq([ %(DROP DATABASE IF EXISTS "#{described_class.name_for('old')}" WITH (FORCE)) ])
  end

  it "creates and drops nothing for a rejected target" do
    allow(described_class).to receive(:server).and_return(host: "db.example.com", port: 5432, user: nil, password: nil)
    expect { described_class.with_databases("old") { raise "not reached" } }.to raise_error(/not on this machine/)
    expect(statements).to eq([])
  end

  it "does not drop when the server changed after creation" do
    servers = [ { host: "localhost", port: 5432, user: nil, password: nil }, { host: "localhost", port: 6543, user: nil, password: nil } ]
    allow(described_class).to receive(:server) { servers.first }
    expect do
      described_class.with_databases("old") { servers.shift }
    end.to raise_error(/server changed/)
    expect(statements.grep(/DROP/)).to eq([])
  end

  it "percent-encodes credentials as URI components" do
    url = described_class.url("cornerstone_payroll_seedcompat_1_old", host: "localhost", port: 5432, user: "a b", password: "p+q r")
    expect(url).to eq("postgres://a%20b:p%2Bq%20r@localhost:5432/cornerstone_payroll_seedcompat_1_old")
  end

  it "keeps a .env out of child processes with the boot shim, and only there" do
    Dir.mktmpdir("dotenv-shim") do |dir|
      File.write(File.join(dir, ".env"), "SEED_SHIM_PROBE_SECRET=from-dotenv\n")
      probe = 'require "bundler/setup"; require "dotenv"; Dotenv.load; print ENV.fetch("SEED_SHIM_PROBE_SECRET", "unset")'
      env = { "BUNDLE_GEMFILE" => Rails.root.join("Gemfile").to_s }
      shimmed, = Open3.capture2(env.merge("RUBYOPT" => "-r#{Rails.root.join('spec/fixtures/seed_compat/boot_shim.rb')}"), "ruby", "-e", probe, chdir: dir)
      plain, = Open3.capture2(env, "ruby", "-e", probe, chdir: dir)
      expect(shimmed).to eq("unset")
      expect(plain).to eq("from-dotenv")
    end
  end

  it "drops what it created after the block, on the same server" do
    names = described_class.with_databases("old", "new") { |created| created }
    expect(names.keys).to eq(%w[old new])
    expect(statements.grep(/DROP/).size).to eq(2)
  end
end
