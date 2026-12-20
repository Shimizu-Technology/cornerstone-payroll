# frozen_string_literal: true

# The local production copy's fictional data, seeded only from the files
# pinned in ops/local-prod/fixtures.lock (ops/local-prod/up.sh runs these;
# db/seeds.rb refuses DEPLOYMENT_ENV=local).
namespace :local_prod do
  namespace :synthetic do
    desc "Verify ops/local-prod/fixtures.lock and run its seed files (local production copy only)"
    task seed: :environment do
      LocalProd::SyntheticSeed.new.run!
    rescue LocalProd::FixtureManifest::Refused => e
      abort "[local_prod:synthetic:seed] #{e.message}"
    end

    desc "Verify ops/local-prod/fixtures.lock and run ops/local-prod/bootstrap.rb (local production copy only)"
    task bootstrap: :environment do
      LocalProd::SyntheticSeed.new.bootstrap!
    rescue LocalProd::FixtureManifest::Refused => e
      abort "[local_prod:synthetic:bootstrap] #{e.message}"
    end

    desc "Install the demo-shape triggers on organizations and companies (local production copy only; up.sh runs it after cluster identity)"
    task install_guards: :environment do
      LocalProd::DemoGuards.install!
      LocalProd::DemoGuards.status.each { |check| puts "PASS  #{check[:name]}" }
    rescue LocalProd::DemoGuards::Refused => e
      abort "[local_prod:synthetic:install_guards] #{e.message}"
    end

    desc "Read back the demo-shape triggers: table, events, timing, level, function and its hash (read-only)"
    task guards: :environment do
      abort "[local_prod:synthetic:guards] runs only in a local production copy" unless LocalProd::DemoGuards.local_production?

      checks = LocalProd::DemoGuards.status
      checks.each { |check| puts "#{check[:ok] ? 'PASS' : 'FAIL'}  #{check[:name]}" }
      abort "[local_prod:synthetic:guards] #{checks.count { |check| !check[:ok] }} check(s) failed" unless checks.all? { |check| check[:ok] }
    end

    desc "List the files in ops/local-prod/fixtures.lock whose SHA-256 no longer matches (changes nothing)"
    task :check do
      require_relative "../local_prod/fixture_manifest"
      root = Pathname(__dir__).join("../../..").realpath
      lock = root.join(LocalProd::FixtureManifest::LOCK_PATH)
      stale = LocalProd::FixtureManifest.new(repo_root: root, text: lock.read).stale_entries
      abort "Changed since #{LocalProd::FixtureManifest::LOCK_PATH} was locked:\n#{stale.map { |entry| "  #{entry.kind} #{entry.path}" }.join("\n")}" if stale.any?
      puts "Every file in #{LocalProd::FixtureManifest::LOCK_PATH} matches its SHA-256."
    end

    desc "Rewrite the SHA-256 of every hashed file in ops/local-prod/fixtures.lock (review the diff)"
    task :relock do
      require_relative "../local_prod/fixture_manifest"
      root = Pathname(__dir__).join("../../..").realpath
      lock = root.join(LocalProd::FixtureManifest::LOCK_PATH)
      lock.write(LocalProd::FixtureManifest.new(repo_root: root, text: lock.read).relocked_text(lock.read))
      puts "Rewrote #{LocalProd::FixtureManifest::LOCK_PATH}; review the diff before committing."
    end
  end
end
