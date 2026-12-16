# frozen_string_literal: true

require "rails_helper"

RSpec.describe LocalProd::FixtureManifest do
  let(:repo_root) { Rails.root.parent }
  let(:manifest) { described_class.load }

  # A copy of the repository's manifest files under a temporary root, so a
  # test can change one byte without touching the checkout.
  def copied_root(dir)
    manifest.hashed.each do |entry|
      FileUtils.mkdir_p(File.join(dir, File.dirname(entry.path)))
      FileUtils.cp(repo_root.join(entry.path), File.join(dir, entry.path))
    end
    FileUtils.mkdir_p(File.join(dir, "ops/local-prod"))
    FileUtils.cp(repo_root.join(described_class::LOCK_PATH), File.join(dir, described_class::LOCK_PATH))
    Pathname(dir).realpath
  end

  def flip_one_byte(path)
    bytes = File.binread(path)
    bytes[-2] = bytes[-2] == "a" ? "b" : "a"
    File.binwrite(path, bytes)
  end

  def seed_runner(root)
    LocalProd::SyntheticSeed.new(manifest: described_class.load(repo_root: root), out: StringIO.new, guard: -> { true })
  end

  it "matches every listed file in this checkout (relock after a reviewed change)" do
    expect { manifest.verify! }.not_to raise_error
    expect(manifest.seeds.map(&:path)).to eq(%w[
      api/db/seeds/tax_configs.rb api/db/seeds/information_return_thresholds.rb api/db/seeds/delivery_disclosures.rb
      api/db/seeds/certified_payroll_rule_sets.rb api/db/seeds/guam_ccpwr_schedules.rb
      api/db/seeds/prevailing_wage_cash_fringe_tax_rule.rb api/db/seeds/annual_retirement_limits.rb api/db/seeds/legacy_tax_tables.rb
    ])
    expect(manifest.employer_keys).to eq([ DemoCompany::Roster::KITCHEN, DemoCompany::Roster::CATERING ])
  end

  it "runs the same reference seeds, in the same order, as db/seeds.rb" do
    loads = Rails.root.join("db/seeds.rb").read.scan(/^load Rails\.root\.join\("([^"]+)"\)/).flatten.map { |path| "api/#{path}" }
    expect(manifest.seeds.map(&:path)).to eq(loads)
  end

  it "never lists db/seeds.rb, which holds the development-only customer bootstrap" do
    expect(manifest.entries.map(&:path)).not_to include("api/db/seeds.rb")
  end

  [ "api/db/seeds/tax_config_2027_draft.rb", "api/db/migrate/support/guam_ccpwr_schedule_seeds.rb" ].each do |path|
    it "stops before any seed, with nothing written, when one byte of #{File.basename(path)} changes" do
      Dir.mktmpdir("fixture-manifest") do |dir|
        root = copied_root(dir)
        flip_one_byte(root.join(path))
        runner = seed_runner(root)

        expect(Kernel).not_to receive(:load)
        expect { runner.run! }.to raise_error(described_class::Refused, /#{Regexp.escape(path)} does not match/)
        expect(AnnualTaxConfig.count + TaxTable.count + GuamCcpwrSchedule.count).to eq(0)
      end
    end
  end

  it "stops before any seed when a seed file loads a path under db/ that the manifest doesn't list, even after relocking" do
    Dir.mktmpdir("fixture-manifest") do |dir|
      root = copied_root(dir)
      seed = root.join("api/db/seeds/information_return_thresholds.rb")
      seed.write("#{seed.read}load Rails.root.join(\"db/seeds/unlisted_fixture.rb\")\n")
      lock = root.join(described_class::LOCK_PATH)
      lock.write(described_class.new(repo_root: root, text: lock.read).relocked_text(lock.read))
      runner = seed_runner(root)

      expect(Kernel).not_to receive(:load)
      expect { runner.run! }.to raise_error(described_class::Refused, %r{loads api/db/seeds/unlisted_fixture\.rb, which .* doesn't list})
    end
  end

  def append_and_relock(root, path, code)
    seed = root.join(path)
    seed.write("#{seed.read}#{code}\n")
    lock = root.join(described_class::LOCK_PATH)
    lock.write(described_class.new(repo_root: root, text: lock.read).relocked_text(lock.read))
  end

  {
    "Kernel.load" => 'Kernel.load(Rails.root.join("db/seeds/unlisted_fixture.rb"))',
    "a second statement on the same line" => 'puts "seeding"; load Rails.root.join("db/seeds/unlisted_fixture.rb")',
    "a conditional require_relative" => 'require_relative "unlisted_fixture" if Rails.env.production?',
    "::Kernel.require inside a block" => '[ 1 ].each { ::Kernel.require Rails.root.join("db/seeds/unlisted_fixture").to_s }',
    "an indirect send(:load)" => 'send(:load, "db/seeds/legacy_tax_tables.rb")',
    "a computed path" => 'load Rails.root.join("db", "seeds", "unlisted_fixture.rb")',
    "self.load" => 'self.load(Rails.root.join("db/seeds/unlisted_fixture.rb"))',
    "self.require_relative" => 'self.require_relative "unlisted_fixture"',
    "self.require" => 'self.require Rails.root.join("db/seeds/unlisted_fixture").to_s',
    "a suffix expression on a listed path" => 'load Rails.root.join("db/seeds/legacy_tax_tables.rb").to_s.sub("legacy_tax_tables", "unlisted_fixture")',
    "an interpolated path" => 'name = "unlisted"; require_relative "#{name}_fixture"'
  }.each do |form, code|
    it "stops before any seed for #{form} of an unlisted file, even after relocking, and runs nothing" do
      Dir.mktmpdir("fixture-manifest") do |dir|
        root = copied_root(dir)
        # The unlisted file leaves a marker if anything ever executes it.
        marker = File.join(dir, "unlisted-ran")
        root.join("api/db/seeds/unlisted_fixture.rb").write("File.write(#{marker.inspect}, \"ran\")\n")
        append_and_relock(root, "api/db/seeds/information_return_thresholds.rb", code)
        runner = seed_runner(root)

        expect(Kernel).not_to receive(:load)
        expect { runner.run! }.to raise_error(described_class::Refused, /doesn't list|can't resolve|indirectly|may not use/)
        expect(File).not_to exist(marker)
      end
    end
  end

  it "allows library requires and listed files only" do
    Dir.mktmpdir("fixture-manifest") do |dir|
      root = copied_root(dir)
      append_and_relock(root, "api/db/seeds/legacy_tax_tables.rb", 'require "bigdecimal/util"' + "\n" +
        'require Rails.root.join("db/migrate/support/guam_ccpwr_schedule_seeds")')
      expect { described_class.load(repo_root: root).verify! }.not_to raise_error
    end
  end

  it "pins the terms and privacy pair the employee site serves at /terms and /privacy" do
    redirects = repo_root.join("web/deploy/employee/_redirects").read
    served = %w[/terms /privacy].map { |route| redirects[%r{^#{route}\s+/legal/(\S+)\s+200$}, 1] }
    expect(served).to all(be_present)
    expect(manifest.terms.map { |entry| File.basename(entry.path) }).to match_array(served)
  end

  it "refuses a seed file that loads something the check can't resolve" do
    Dir.mktmpdir("fixture-manifest") do |dir|
      root = copied_root(dir)
      seed = root.join("api/db/seeds/legacy_tax_tables.rb")
      seed.write("#{seed.read}require some_path\n")
      lock = root.join(described_class::LOCK_PATH)
      lock.write(described_class.new(repo_root: root, text: lock.read).relocked_text(lock.read))

      expect { described_class.load(repo_root: root).verify! }.to raise_error(described_class::Refused, /can't resolve/)
    end
  end

  it "refuses a malformed lock" do
    expect { described_class.new(repo_root: repo_root, text: "seed - api/db/seeds/tax_configs.rb\n") }
      .to raise_error(described_class::Refused, /needs a SHA-256/)
    expect { described_class.new(repo_root: repo_root, text: "script #{'0' * 64} api/x.rb\n") }
      .to raise_error(described_class::Refused, /unknown kind/)
    expect { described_class.new(repo_root: repo_root, text: "data #{'0' * 64} ../etc/passwd\n") }
      .to raise_error(described_class::Refused, /plain repository-relative path/)
  end

  it "refuses to seed outside a local production copy" do
    runner = LocalProd::SyntheticSeed.new(manifest: manifest, out: StringIO.new)
    expect(Kernel).not_to receive(:load)
    expect { runner.run! }.to raise_error(LocalProd::SyntheticSeed::Refused, /only in a local production copy/)
    expect { runner.bootstrap! }.to raise_error(LocalProd::SyntheticSeed::Refused, /only in a local production copy/)
  end
end
