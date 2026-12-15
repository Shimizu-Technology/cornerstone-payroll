# frozen_string_literal: true

require "rails_helper"
require "open3"

# M1.1 moved the 2026 AnnualRetirementLimit block and the legacy tax tables
# out of db/seeds.rb into db/seeds/annual_retirement_limits.rb and
# db/seeds/legacy_tax_tables.rb. This proves the extracted seed writes exactly
# what the inline one did, in development, test and production
# (RAILS_ENV=production, DEPLOYMENT_ENV=production), into separate empty
# databases, with no outbound connection.
module SeedCompatibilityPin
  # The M1.1 PR's merge base, and the blob of api/db/seeds.rb at that commit,
  # pinned here rather than read from origin/main (which moves). CI checks out
  # one commit, so the file itself is kept as a fixture and checked against
  # the blob id.
  OLD_SEED_COMMIT = "a644d2c8de74400b6aeb8826f21bf359471018b4"
  OLD_SEED_BLOB = "890d1c83fe28fbca5e94c2ce488fd14251fed3d2"
end

RSpec.describe "db/seeds.rb extraction compatibility" do
  let(:fixtures) { Rails.root.join("spec/fixtures/seed_compat") }
  let(:old_seed) { fixtures.join("seeds_before_extraction.rb") }
  let(:new_seed) { Rails.root.join("db/seeds.rb") }

  # Inert values for the settings production boot requires; nothing here is a
  # real key, URL or service.
  let(:production_settings) do
    {
      "DEPLOYMENT_ENV" => "production",
      "SECRET_KEY_BASE" => "0" * 128,
      "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY" => "1" * 32,
      "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY" => "2" * 32,
      "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT" => "3" * 32,
      "ACTIVE_STORAGE_SERVICE" => "local"
    }
  end

  def git_blob_id(content) = Digest::SHA1.hexdigest("blob #{content.bytesize}\0#{content}")

  # Runs child.rb for both seeds in fresh databases, in parallel. Only the
  # databases this run created are dropped (DisposableSeedDatabases).
  def run_pair(rails_env, settings)
    Dir.mktmpdir("seed-compat") do |dir|
      variants = { "old" => old_seed, "new" => new_seed }
      names = nil
      results = DisposableSeedDatabases.with_databases(*variants.keys) do |created|
        names = created
        threads = variants.map do |variant, seed|
          Thread.new { [ variant, run_child(rails_env, settings, created.fetch(variant), seed, dir, variant) ] }
        end
        # Every child finishes before cleanup drops its database, even when one fails.
        outcomes = threads.map do |thread|
          thread.value
        rescue StandardError => e
          e
        end
        failure = outcomes.find { |outcome| outcome.is_a?(StandardError) }
        raise failure if failure

        outcomes.to_h
      end
      names.each_value { |name| expect(DisposableSeedDatabases.exists?(name)).to be(false) }
      results
    end
  end

  def run_child(rails_env, settings, database, seed, dir, variant)
    output = File.join(dir, "#{variant}.json")
    outbound = File.join(dir, "#{variant}-outbound.log")
    File.write(outbound, "")
    target = DisposableSeedDatabases.server
    env = DisposableSeedDatabases.child_env(settings.merge(
      "RAILS_ENV" => rails_env,
      "RUBYOPT" => "-r#{fixtures.join('outbound_guard.rb')}", "SEED_COMPAT_OUTBOUND_LOG" => outbound,
      "SEED_COMPAT_TARGET" => [ database, target[:host], target[:port] ].join("|"),
      (rails_env == "test" ? "TEST_DATABASE_URL" : "DATABASE_URL") => DisposableSeedDatabases.url(database)
    ))
    stdout, stderr, status = Open3.capture3(env, "bin/rails", "runner", fixtures.join("child.rb").to_s, seed.to_s, output,
      chdir: Rails.root.to_s, unsetenv_others: true)
    raise "#{variant} seed in #{rails_env} failed:\n#{stdout.lines.last(20).join}\n#{stderr.lines.grep_v(/\A\s+from /).last(15).join}" unless status.success?

    JSON.parse(File.read(output)).merge("outbound" => File.read(outbound).lines.map(&:chomp), "stdout" => stdout)
  end

  it "pins the pre-extraction db/seeds.rb at the merge base" do
    expect(git_blob_id(old_seed.binread)).to eq(SeedCompatibilityPin::OLD_SEED_BLOB)
    from_git, status = Open3.capture2e("git", "rev-parse", "--verify", "--quiet", "#{SeedCompatibilityPin::OLD_SEED_COMMIT}:api/db/seeds.rb", chdir: Rails.root.to_s)
    expect(from_git.strip).to eq(SeedCompatibilityPin::OLD_SEED_BLOB) if status.success?
  end

  {
    "development" => {},
    "test" => {},
    "production" => :production_settings
  }.each do |rails_env, settings_name|
    it "writes the same business data as the pinned inline seed in #{rails_env}, idempotently, with no outbound connection" do
      settings = settings_name.is_a?(Symbol) ? public_send(settings_name) : settings_name
      results = run_pair(rails_env, settings)
      old, new = results.values_at("old", "new")

      [ old, new ].each do |result|
        expect(result).to include("rails_env" => rails_env, "deployment_env" => settings["DEPLOYMENT_ENV"])
        # Every resolved configuration was the disposable database, checked before connecting.
        expect(result.dig("isolation", "target")).to eq(result.fetch("database"))
        expect(result.dig("isolation", "configs")).to eq(rails_env == "production" ? %w[primary cache queue cable] : %w[primary])
        # Only the child's own probe of the guard was refused; nothing else left the machine.
        expect(result.fetch("guard_probe")).to eq("refused")
        expect(result.fetch("outbound")).to eq([ "Addrinfo.getaddrinfo seedcompat-guard-probe.invalid" ])
      end

      # Normalized values (every column except ids and timestamps, sorted by
      # natural key) and the insertion order of every table.
      expect(new.fetch("first").keys).to match_array(old.fetch("first").keys)
      new.fetch("first").each do |table, snapshot|
        expect(snapshot.fetch("rows")).to eq(old.dig("first", table, "rows")), "#{table} rows differ in #{rails_env}"
        expect(snapshot.fetch("insertion_order")).to eq(old.dig("first", table, "insertion_order")), "#{table} order differs in #{rails_env}"
        expect(snapshot.fetch("rows")).not_to be_empty, "#{table} was not seeded in #{rails_env}"
      end

      # A second run changes no business rows.
      expect(new.fetch("second")).to eq(new.fetch("first"))
      expect(new.fetch("second")).to eq(old.fetch("second"))

      # Audit side effects, compared separately: the same rows per run.
      expect(new.fetch("audit_after_first")).to eq(old.fetch("audit_after_first"))
      expect(new.fetch("audit_after_second")).to eq(old.fetch("audit_after_second"))
      expect(new.dig("audit_after_first", "TaxConfigAuditLog")).not_to be_empty
      expect(new.dig("audit_after_second", "TaxConfigAuditLog").size).to be > new.dig("audit_after_first", "TaxConfigAuditLog").size
    end
  end
end
