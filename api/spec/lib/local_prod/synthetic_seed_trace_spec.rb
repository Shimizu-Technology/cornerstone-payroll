# frozen_string_literal: true

require "rails_helper"
require "open3"

# The db/ scan alone would miss application files that supply seeded values
# (AnnualTaxConfig, DeliveryDisclosures::DraftSeeds, DemoCompany::QuickbooksSample).
# This traces every application file Zeitwerk autoloads during a synthetic
# seed and bootstrap, and fails on any that ops/local-prod/fixtures.lock lists
# neither as data (hashed) nor as reviewed code-only.
RSpec.describe "local-prod synthetic seed autoload trace" do
  let(:manifest) { LocalProd::FixtureManifest.load }

  def trace
    Dir.mktmpdir("synthetic-trace") do |dir|
      output = File.join(dir, "trace.json")
      # What up.sh hands bootstrap: Clerk user ids (stub-shaped) and the kiosk PIN on standard input.
      clerk_json = File.join(dir, "clerk.json")
      ids = JSON.parse(Rails.root.parent.join("ops/local-prod/fixtures.json").read).fetch("identities")
        .to_h { |identity| [ identity.fetch("key"), "user_trace#{identity.fetch('key').delete('-')}" ] }
      File.write(clerk_json, JSON.generate("identities" => ids))
      DisposableSeedDatabases.with_databases("trace") do |created|
        name = created.fetch("trace")
        target = DisposableSeedDatabases.server
        env = DisposableSeedDatabases.child_env({
          "RAILS_ENV" => "test", "TEST_DATABASE_URL" => DisposableSeedDatabases.url(name),
          "SEED_COMPAT_TARGET" => [ name, target[:host], target[:port] ].join("|"),
          "LP_CLERK_JSON" => clerk_json, "LP_TENANT_ORIGIN_SUFFIX" => ".cornerstone.localhost:8443"
        })
        stdout, stderr, status = Open3.capture3(env, "bin/rails", "runner", "spec/fixtures/seed_compat/trace_child.rb", output,
          chdir: Rails.root.to_s, unsetenv_others: true, stdin_data: JSON.generate("employee-02" => "604213"))
        raise "trace failed:\n#{stdout.lines.last(20).join}\n#{stderr.lines.grep_v(/\A\s+from /).last(15).join}" unless status.success?

        [ JSON.parse(File.read(output)).fetch("loaded"), stdout ]
      end
    end
  end

  it "autoloads only files the manifest lists as data or reviewed code-only" do
    loaded, log = trace

    unlisted = loaded - manifest.data_paths - manifest.code_paths
    expect(unlisted).to eq([]), "add these to ops/local-prod/fixtures.lock (data if they supply seeded values, else code), after review:\n" \
                                 "#{unlisted.map { |path| "code - #{path}" }.join("\n")}"
    # The trace saw the data files it exists to catch.
    expect(loaded).to include("api/app/models/annual_tax_config.rb", "api/app/services/delivery_disclosures/draft_seeds.rb",
      "api/app/services/demo_company/quickbooks_sample.rb", "api/app/services/demo_company/seed.rb")

    # The seed log names only manifest entries.
    seeded = log.lines.grep(/\A\[local_prod:synthetic\] (seed|load|require|bootstrap) /).map { |line| line.split[2] }
    expect(seeded).not_to be_empty
    expect(seeded - manifest.hashed.map(&:path)).to eq([])
  end
end
