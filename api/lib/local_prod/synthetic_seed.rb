# frozen_string_literal: true

module LocalProd
  # Seeds the local production copy from ops/local-prod/fixtures.lock alone,
  # never db/seeds.rb (which refuses DEPLOYMENT_ENV=local). Every hash is
  # verified before the first file runs. While the seeds run, a top-level
  # load or require of a repository file the manifest doesn't list is refused
  # before that file is read, and each one that is listed is logged.
  class SyntheticSeed
    class Refused < FixtureManifest::Refused; end

    # The one place that decides this process is a local production copy;
    # bootstrap.rb asks it too.
    def self.local_production? = LocalDeployment.local? && Rails.env.production?

    def initialize(manifest: FixtureManifest.load, out: $stdout, guard: -> { self.class.local_production? })
      @manifest = manifest
      @out = out
      @guard = guard
    end

    def run!
      raise Refused, "local_prod:synthetic:seed runs only in a local production copy (DEPLOYMENT_ENV=local)" unless @guard.call

      @manifest.verify!
      log "verified #{@manifest.hashed.size} files against #{FixtureManifest::LOCK_PATH}"
      traced do
        @manifest.seeds.each do |entry|
          log "seed #{entry.path} sha256=#{entry.sha256[0, 12]}"
          Kernel.load(@manifest.file!(entry.path).to_s)
        end
      end
      log "seeded #{@manifest.seeds.size} manifest seed files"
    end

    # Loads bootstrap.rb (verified with everything else) the same way.
    def bootstrap!
      raise Refused, "local_prod:synthetic:bootstrap runs only in a local production copy (DEPLOYMENT_ENV=local)" unless @guard.call

      @manifest.verify!
      entry = @manifest.of("bootstrap").first || raise(Refused, "#{FixtureManifest::LOCK_PATH} lists no bootstrap file")
      log "bootstrap #{entry.path} sha256=#{entry.sha256[0, 12]}"
      traced { Kernel.load(@manifest.file!(entry.path).to_s) }
    end

    private

    def log(message) = @out.puts("[local_prod:synthetic] #{message}")

    # Seed files call load and require at the top level, where self is main;
    # a singleton method there sees each call first.
    def traced
      main = TOPLEVEL_BINDING.receiver
      tracer = self
      kernel_load = Kernel.instance_method(:load)
      kernel_require = Kernel.instance_method(:require)
      main.define_singleton_method(:load) do |path, wrap = false|
        tracer.send(:check!, "load", path)
        kernel_load.bind_call(self, path, wrap)
      end
      main.define_singleton_method(:require) do |path|
        tracer.send(:check!, "require", path)
        kernel_require.bind_call(self, path)
      end
      yield
    ensure
      %i[load require].each { |name| main.singleton_class.send(:remove_method, name) if main.singleton_methods.include?(name) }
    end

    def check!(method, path)
      full = Pathname(path.to_s)
      return unless full.absolute? && full.to_s.start_with?("#{@manifest.repo_root}/")

      relative = full.relative_path_from(@manifest.repo_root).to_s
      relative = "#{relative}.rb" if method == "require" && !relative.end_with?(".rb")
      return unless relative.start_with?("api/db/")

      raise Refused, "#{relative} is not in #{FixtureManifest::LOCK_PATH}; refusing to #{method} it" unless @manifest.listed?(relative)

      log "#{method} #{relative}"
    end
  end
end
