# frozen_string_literal: true

# Traces every application file autoloaded while the local production copy's
# synthetic seed runs (spec/lib/local_prod/synthetic_seed_trace_spec.rb), in
# its own lazily loading Rails process and disposable database: the manifest
# seeds (local_prod:synthetic:seed) and ops/local-prod/bootstrap.rb
# (local_prod:synthetic:bootstrap). Writes repository-relative paths as JSON.
#
#   bin/rails runner spec/fixtures/seed_compat/trace_child.rb OUTPUT.json
require_relative "isolation"

output = ARGV.fetch(0)
SeedCompatIsolation.verify!
abort "trace: eager loading is on, so nothing would be traced" if Rails.application.config.eager_load

connection = ActiveRecord::Base.connection
abort "trace: #{connection.current_database} is not a disposable seedcompat database" unless
  connection.current_database.match?(/\Acornerstone_payroll_seedcompat_\d+_trace\z/)
abort "trace: #{connection.current_database} is not empty" if connection.tables.any?

ActiveRecord::Schema.verbose = false
%w[schema cache_schema queue_schema cable_schema].each { |name| load Rails.root.join("db/#{name}.rb") }
ActiveRecord::Base.connection.schema_cache.clear!
ActiveRecord::Base.descendants.each(&:reset_column_information)

root = Rails.root.parent
loaded = []
# Files only: an implicit namespace (a directory) has no code of its own.
Rails.autoloaders.each do |loader|
  loader.on_load { |_cpath, _value, abspath| loaded << Pathname(abspath).relative_path_from(root).to_s if abspath.end_with?(".rb") }
end

# bootstrap.rb and the rake tasks run only in a local production copy; this
# lazily loading test process stands in for one while it is traced, without
# changing Rails.env or DEPLOYMENT_ENV (which would change what code runs).
LocalProd::SyntheticSeed.singleton_class.prepend(Module.new { def local_production? = true })
seed = LocalProd::SyntheticSeed.new
seed.run!
seed.bootstrap!

File.write(output, JSON.pretty_generate("loaded" => loaded.uniq.sort))
