# frozen_string_literal: true

require "cgi"
require "pg"

# Disposable databases for seed-level specs that need a real, empty database
# in their own Rails process (spec/db/seed_compatibility_spec.rb). They live
# on the repo's own test PostgreSQL server, use unique names
# cornerstone_payroll_seedcompat_<pid>_<variant>, and are dropped afterwards.
# The target is printed and checked before anything is created.
module DisposableSeedDatabases
  PREFIX = "cornerstone_payroll_seedcompat"
  NAME = /\A#{PREFIX}_\d+_(old|new|trace)\z/
  LOOPBACK = %w[localhost 127.0.0.1 ::1].freeze

  module_function

  def server
    config = ActiveRecord::Base.configurations.configs_for(env_name: "test", name: "primary").configuration_hash
    { host: config[:host].presence || "localhost", port: Integer(config[:port] || 5432), user: config[:username], password: config[:password] }
  end

  def name_for(variant) = "#{PREFIX}_#{Process.pid}_#{variant}"

  # The same refusals as AGENTS.md's database rule, applied to this server.
  def check_target!(name)
    target = server
    raise "#{name} is not a disposable seedcompat database name" unless name.match?(NAME)
    raise "the test database server #{target[:host]} is not on this machine" unless LOOPBACK.include?(target[:host])

    routing = %w[PGSERVICE PGHOSTADDR].select { |key| ENV[key].present? }
    routing << "PGHOST" if ENV["PGHOST"].present? && !LOOPBACK.include?(ENV["PGHOST"]) && !ENV["PGHOST"].start_with?("/")
    raise "refusing seed databases with #{routing.join(', ')} set" if routing.any?

    puts "seed database target: #{name} #{target[:host]} #{target[:port]}"
  end

  def create!(name)
    check_target!(name)
    maintenance { |connection| connection.exec("CREATE DATABASE #{connection.quote_ident(name)}") }
  end

  def drop!(name)
    raise "#{name} is not a disposable seedcompat database name" unless name.match?(NAME)

    maintenance { |connection| connection.exec("DROP DATABASE IF EXISTS #{connection.quote_ident(name)} WITH (FORCE)") }
  end

  def exists?(name)
    maintenance { |connection| connection.exec_params("SELECT 1 FROM pg_database WHERE datname = $1", [ name ]).ntuples == 1 }
  end

  def url(name)
    target = server
    credentials = target[:user] ? "#{CGI.escape(target[:user])}#{":#{CGI.escape(target[:password])}" if target[:password]}@" : ""
    host = target[:host] == "::1" ? "[::1]" : target[:host]
    "postgres://#{credentials}#{host}:#{target[:port]}/#{name}"
  end

  def maintenance
    target = server
    connection = PG.connect(host: target[:host], port: target[:port], user: target[:user], password: target[:password], dbname: "postgres")
    yield connection
  ensure
    connection&.close
  end
end
