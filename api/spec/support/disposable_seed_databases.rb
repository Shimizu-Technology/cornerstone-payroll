# frozen_string_literal: true

require "erb"
require "pg"

# Disposable databases for seed-level specs that need a real, empty database
# in their own Rails process (spec/db/seed_compatibility_spec.rb and the
# synthetic seed trace). They live on the repo's own test PostgreSQL server,
# use unique names cornerstone_payroll_seedcompat_<pid>_<variant>, and are
# dropped afterwards. The target is printed and checked before anything is
# created, and only databases this session created are ever dropped, after
# the same server is checked again.
module DisposableSeedDatabases
  PREFIX = "cornerstone_payroll_seedcompat"
  NAME = /\A#{PREFIX}_\d+_(old|new|trace)\z/
  LOOPBACK = %w[localhost 127.0.0.1 ::1].freeze
  # Settings a child process must never receive from anywhere but the spec.
  SENSITIVE_ENV = /DATABASE_URL|API_KEY|SECRET|TOKEN|PASSWORD|ACCESS_KEY|\A(R2|RESEND|CLERK|AWS|SENTRY|POSTHOG|OPENROUTER|WORKOS|PG)_?/

  module_function

  def server
    config = ActiveRecord::Base.configurations.configs_for(env_name: "test", name: "primary").configuration_hash
    { host: config[:host].presence || "localhost", port: Integer(config[:port] || 5432), user: config[:username], password: config[:password] }
  end

  def name_for(variant) = "#{PREFIX}_#{Process.pid}_#{variant}"

  # The same refusals as AGENTS.md's database rule, applied to this server.
  def check_target!(name, target)
    raise "#{name} is not a disposable seedcompat database name" unless name.match?(NAME)
    raise "the test database server #{target[:host]} is not on this machine" unless LOOPBACK.include?(target[:host])

    routing = %w[PGSERVICE PGHOSTADDR].select { |key| ENV[key].present? }
    routing << "PGHOST" if ENV["PGHOST"].present? && !LOOPBACK.include?(ENV["PGHOST"]) && !ENV["PGHOST"].start_with?("/")
    raise "refusing seed databases with #{routing.join(', ')} set" if routing.any?
  end

  # Creates each variant's database, yields their names, and drops exactly
  # the ones it created, even when a later creation or the block fails.
  def with_databases(*variants)
    session = Session.new
    yield variants.to_h { |variant| [ variant, session.create!(name_for(variant)) ] }
  ensure
    session&.cleanup!
  end

  def url(name, target = server)
    encode = ->(value) { ERB::Util.url_encode(value) }
    credentials = target[:user] ? "#{encode.(target[:user])}#{":#{encode.(target[:password])}" if target[:password]}@" : ""
    host = target[:host] == "::1" ? "[::1]" : target[:host]
    "postgres://#{credentials}#{host}:#{target[:port]}/#{name}"
  end

  def exists?(name)
    maintenance(server) { |connection| connection.exec_params("SELECT 1 FROM pg_database WHERE datname = $1", [ name ]).ntuples == 1 }
  end

  def maintenance(target)
    connection = PG.connect(host: target[:host], port: target[:port], user: target[:user], password: target[:password], dbname: "postgres")
    yield connection
  ensure
    connection&.close
  end

  # The child process's environment: nothing inherited but the basics, the
  # boot shim (no .env; spec/fixtures/seed_compat/boot_shim.rb) loaded before
  # Rails, and only the settings the spec passes. extra_requires go on RUBYOPT too.
  def child_env(settings, extra_requires: [])
    requires = [ Rails.root.join("spec/fixtures/seed_compat/boot_shim.rb"), *extra_requires ].map { |file| "-r#{file}" }
    env = { "HOME" => Dir.home, "PATH" => ENV.fetch("PATH"), "LANG" => ENV.fetch("LANG", "en_US.UTF-8"), "TMPDIR" => Dir.tmpdir,
            "BUNDLE_GEMFILE" => Rails.root.join("Gemfile").to_s, "RUBYOPT" => requires.join(" ") }
    env["RBENV_VERSION"] = ENV["RBENV_VERSION"] if ENV["RBENV_VERSION"]
    # Authentication only, never routing: a password the test URL leaves out.
    env["PGPASSWORD"] = ENV["PGPASSWORD"] if ENV["PGPASSWORD"].present?
    env.merge(settings).merge("SEED_COMPAT_PROVIDED_ENV" => (env.keys + settings.keys).uniq.join(","))
  end

  class Session
    attr_reader :created

    def initialize
      @server = DisposableSeedDatabases.server
      @created = []
    end

    def create!(name)
      DisposableSeedDatabases.check_target!(name, @server)
      puts "seed database target: #{name} #{@server[:host]} #{@server[:port]}"
      DisposableSeedDatabases.maintenance(@server) { |connection| connection.exec("CREATE DATABASE #{connection.quote_ident(name)}") }
      @created << name
      name
    end

    def url(name) = DisposableSeedDatabases.url(name, @server)

    def cleanup!
      return if @created.empty?
      raise "the test database server changed since #{@created.join(', ')} were created; not dropping them" unless DisposableSeedDatabases.server == @server

      @created.reverse_each do |name|
        DisposableSeedDatabases.check_target!(name, @server)
        DisposableSeedDatabases.maintenance(@server) { |connection| connection.exec("DROP DATABASE IF EXISTS #{connection.quote_ident(name)} WITH (FORCE)") }
      end
      @created.clear
    end
  end
end
