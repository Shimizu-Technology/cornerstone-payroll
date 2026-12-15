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
