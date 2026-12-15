# frozen_string_literal: true

require "pg"
require "uri"
require_relative "database_connection_timeouts"
require_relative "staging_database_policy"

# DEPLOYMENT_ENV=rehearsal runs the production build (RAILS_ENV=production)
# for the isolated Oregon rehearsal of the Tax migration (p4.07, #999): a
# throwaway Payroll database and a rehearsal-only Tax document bucket in
# us-west-2, read from a cornerstone-tax snapshot and its legacy bucket.
#
# Nothing leaves the process except S3 requests for those buckets: the
# rehearsal buckets in us-west-2, and the legacy bucket read with GET and HEAD
# only. Neither the legacy bucket nor the snapshot database may be a
# production or shared one. Every other host (mail, SMS, webhooks, Clerk, AI, error reporting) is
# refused at the socket, and boot refuses the credentials and settings that
# would reach one, Payroll's own document storage off local disk, and a
# database URL on a production host. It is independent of staging and local
# deployment, which keep their own rules unchanged.
#
# Errors contain setting names only; never URLs, bucket names or secrets.
module RehearsalDeployment
  class ConfigurationError < StandardError; end
  class Blocked < StandardError; end

  MODE = "isolated_oregon"
  STORAGE_REGION = "us-west-2"
  DATABASE_REGION = "aws-us-west-2"
  BUCKET_MARKER = "rehearsal"
  PRODUCTION_BUCKETS = %w[
    cornerstone-tax-documents-prod-usw2 cornerstone-tax-backups-prod-usw2 cornerstone-tax-upload-scan-prod-usw2
  ].freeze
  # Payroll's and the Tax backup and scan buckets, wherever this runs.
  SHARED_BUCKET_ENV = %w[R2_BUCKET_NAME R2_BUCKET BACKUP_S3_BUCKET TAX_BACKUP_S3_BUCKET UPLOAD_SCAN_BUCKET].freeze
  TARGET_BUCKET_ENV = %w[TAX_DOCUMENTS_BUCKET TAX_QUARANTINE_BUCKET].freeze
  TRUTHY = %w[true 1 yes].freeze
  # Everything that would send mail, reach another service or write
  # somewhere other than the rehearsal buckets.
  REMOTE_SETTINGS = %w[
    RESEND_API_KEY SENTRY_DSN RACK_ATTACK_REDIS_URL
    R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_PUBLIC_URL R2_ENDPOINT
    BACKUP_S3_BUCKET BACKUP_S3_ACCESS_KEY_ID BACKUP_S3_SECRET_ACCESS_KEY BACKUP_S3_ENDPOINT
    TAX_BACKUP_S3_BUCKET TAX_BACKUP_S3_ACCESS_KEY_ID TAX_BACKUP_S3_SECRET_ACCESS_KEY TAX_BACKUP_S3_ENDPOINT
    UPLOAD_SCAN_BUCKET UPLOAD_SCAN_ACCESS_KEY_ID UPLOAD_SCAN_SECRET_ACCESS_KEY UPLOAD_SCAN_ENDPOINT UPLOAD_SCAN_CLAMAV_HOST
    TAX_STORAGE_ENDPOINT AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
    OPENROUTER_API_KEY CST_INGEST_URL CST_API_TOKEN CST_SHARED_SECRET WORKOS_API_KEY WORKOS_CLIENT_ID
  ].freeze
  DATABASE_SETTINGS = %w[
    DATABASE_URL RLS_DATABASE_URL MIGRATION_DATABASE_URL CACHE_DATABASE_URL QUEUE_DATABASE_URL CABLE_DATABASE_URL
    CACHE_MIGRATION_DATABASE_URL QUEUE_MIGRATION_DATABASE_URL CABLE_MIGRATION_DATABASE_URL
    MIGRATION_CACHE_DATABASE_URL MIGRATION_QUEUE_DATABASE_URL MIGRATION_CABLE_DATABASE_URL
  ].freeze
  LIVE_KEY = /\A(?:sk|pk)_live_/
  READ_METHODS = %w[GET HEAD].freeze

  module_function

  def rehearsal?(env = ENV)
    env["DEPLOYMENT_ENV"] == "rehearsal"
  end

  def validate!(env: ENV)
    return true unless rehearsal?(env)

    failure = setting_failure(env)
    fail!(failure) if failure
    remote = REMOTE_SETTINGS.select { |name| env[name].to_s.strip != "" }
    fail!("Remove #{remote.join(', ')} for DEPLOYMENT_ENV=rehearsal") if remote.any?
    live = env.select { |_name, value| value.to_s.strip.match?(LIVE_KEY) }.keys.sort
    fail!("DEPLOYMENT_ENV=rehearsal is refused with live keys (#{live.join(', ')})") if live.any?
    unless env["ACTIVE_STORAGE_SERVICE"] == "local" && env["R2_STORAGE_BACKEND"] == "local"
      fail!("DEPLOYMENT_ENV=rehearsal requires ACTIVE_STORAGE_SERVICE=local and R2_STORAGE_BACKEND=local")
    end
    scanner = env["UPLOAD_SCANNER"].to_s.strip.downcase
    fail!("Remove UPLOAD_SCANNER or set UPLOAD_SCANNER=noop for DEPLOYMENT_ENV=rehearsal") unless [ "", "noop" ].include?(scanner)
    validate_databases!(env)
    true
  end

  # Why env isn't an isolated Oregon rehearsal (nil when it is): the mode,
  # portal email off, the Oregon regions and the document buckets.
  def setting_failure(env)
    return "TAX_REHEARSAL_MODE must be #{MODE}" unless env["TAX_REHEARSAL_MODE"] == MODE
    if TRUTHY.include?(env["PORTAL_EMAIL_NOTIFICATIONS_ENABLED"].to_s.strip.downcase)
      return "Turn PORTAL_EMAIL_NOTIFICATIONS_ENABLED off: a rehearsal never sends email"
    end
    return "TAX_DATABASE_REGION must be #{DATABASE_REGION}" unless env["TAX_DATABASE_REGION"].to_s.strip == DATABASE_REGION

    storage_failure(env) || source_failure(env)
  end

  # Why the legacy snapshot database is a production one (nil when it isn't):
  # its host, pooled or direct, is on PRODUCTION_DATABASE_HOSTS.
  def source_failure(env)
    url = env["LEGACY_TAX_DATABASE_URL"].to_s.strip
    return nil if url.empty?

    options = conninfo(url)
    return "LEGACY_TAX_DATABASE_URL couldn't be read" unless options

    hosts = database_hosts(options["host"]) + database_hosts(options["hostaddr"])
    return "LEGACY_TAX_DATABASE_URL must not be on PRODUCTION_DATABASE_HOSTS" if production_hosts(env).intersect?(hosts)
    return "LEGACY_TAX_DATABASE_URL must not set hostaddr" if database_hosts(options["hostaddr"]).any?

    nil
  end

  # Why the Tax document storage isn't a rehearsal target in Oregon (nil when
  # it is). TaxDocumentStorage asks this under DEPLOYMENT_ENV=rehearsal.
  def storage_failure(env)
    return "TAX_REHEARSAL_MODE must be #{MODE}" unless env["TAX_REHEARSAL_MODE"] == MODE
    return "TAX_STORAGE_REGION must be #{STORAGE_REGION}" unless env["TAX_STORAGE_REGION"].to_s.strip == STORAGE_REGION
    return "Remove TAX_STORAGE_ENDPOINT: a rehearsal stores Tax documents in AWS S3" unless env["TAX_STORAGE_ENDPOINT"].to_s.strip.empty?
    return "Remove TAX_STORAGE_BACKEND: a rehearsal stores Tax documents in S3" unless env["TAX_STORAGE_BACKEND"].to_s.strip.empty?

    legacy = bucket(env["LEGACY_TAX_S3_BUCKET"])
    return "LEGACY_TAX_S3_BUCKET is required" if legacy.empty?
    return "TAX_DOCUMENTS_BUCKET is required" if bucket(env["TAX_DOCUMENTS_BUCKET"]).empty?

    shared = PRODUCTION_BUCKETS + SHARED_BUCKET_ENV.map { |name| bucket(env[name]) }.reject(&:empty?)
    return "LEGACY_TAX_S3_BUCKET must not be a production or shared bucket" if shared.include?(legacy)

    TARGET_BUCKET_ENV.each do |name|
      target = bucket(env[name])
      next if target.empty?
      return "#{name} must not be the legacy bucket" if target == legacy
      return "#{name} must name a #{BUCKET_MARKER} bucket" unless target.include?(BUCKET_MARKER)
      return "#{name} must not be a production or shared bucket" if shared.include?(target)
    end
    nil
  end

  # A host and port this process may open: S3 for the rehearsal buckets in
  # us-west-2 or the legacy bucket in its region, over HTTPS.
  def outbound_allowed?(host, port, ssl, env: ENV)
    ssl && port == 443 && !buckets_for(host.to_s.downcase.delete_suffix("."), env).nil?
  end

  # A request this process may send: to an allowed host, for an allowed
  # bucket, and only a GET or HEAD for the legacy bucket.
  def request_allowed?(host, path, method, env: ENV)
    host = host.to_s.downcase.delete_suffix(".")
    allowed = buckets_for(host, env)
    return false if allowed.nil?

    name, writable = if allowed.is_a?(Hash)
      requested = URI::DEFAULT_PARSER.unescape(URI.parse(path.to_s).path.to_s).delete_prefix("/").split("/", 2).first.to_s.downcase
      [ requested, allowed[requested] ]
    else
      allowed
    end
    return false if name.empty? || writable.nil?

    writable || READ_METHODS.include?(method.to_s.upcase)
  rescue URI::InvalidURIError
    false
  end

  # For a bucket's virtual host, [bucket, writable]; for a regional path-style
  # host, { bucket => writable } for the buckets it may serve; nil otherwise.
  def buckets_for(host, env)
    buckets = {}
    TARGET_BUCKET_ENV.each { |name| buckets[[ bucket(env[name]), STORAGE_REGION ]] = true }
    legacy_region = env["LEGACY_TAX_S3_REGION"].to_s.strip.downcase
    buckets[[ bucket(env["LEGACY_TAX_S3_BUCKET"]), legacy_region ]] = false unless legacy_region.empty?
    buckets.reject! { |(name, region), _| name.empty? || region.empty? }

    buckets.each do |(name, region), writable|
      virtual = [ "#{name}.s3.#{region}.amazonaws.com" ]
      virtual << "#{name}.s3.amazonaws.com" if region == "us-east-1"
      return [ name, writable ] if virtual.include?(host)
    end
    path_style = buckets.select do |(_name, region), _|
      host == "s3.#{region}.amazonaws.com" || (region == "us-east-1" && host == "s3.amazonaws.com")
    end
    path_style.empty? ? nil : path_style.to_h { |(name, _region), writable| [ name, writable ] }
  end

  # Every database URL must be one host (no routing overrides, no hostaddr)
  # and none may be on PRODUCTION_DATABASE_HOSTS, a pooled host matching a
  # direct one; nor may any of Rails' database configurations, hidden ones
  # (database_tasks: false) included.
  def validate_databases!(env, configs: rails_database_configs)
    failure = routing_failure(env)
    fail!(failure) if failure
    fail!("DEPLOYMENT_ENV=rehearsal requires PRODUCTION_DATABASE_HOSTS") if production_hosts(env).empty?
    fail!("DEPLOYMENT_ENV=rehearsal requires DATABASE_URL") if env["DATABASE_URL"].to_s.strip.empty?

    failure = database_failure(env, configs)
    fail!(failure) if failure
  end

  def routing_failure(env)
    StagingDatabasePolicy::ROUTING_ENV.each do |name|
      next if env[name].to_s.empty? || (name == "PGOPTIONS" && env[name] == DatabaseConnectionTimeouts::PG_OPTIONS)

      return "Remove #{name}: rehearsal database routing overrides are forbidden"
    end
    nil
  end

  # Why a Payroll database setting or Rails database configuration could
  # reach a production database (nil when none can): it names a host on
  # PRODUCTION_DATABASE_HOSTS, sets hostaddr (an address that overrides the
  # host's name), or (a setting) doesn't name exactly one host.
  def database_failure(env, configs)
    production = production_hosts(env)
    DATABASE_SETTINGS.each do |name|
      value = env[name].to_s.strip
      next if value.empty?

      options = conninfo(value)
      return "Invalid #{name} for DEPLOYMENT_ENV=rehearsal" unless options

      hosts = database_hosts(options["host"])
      return "#{name} must not be on PRODUCTION_DATABASE_HOSTS" if production.intersect?(hosts + database_hosts(options["hostaddr"]))
      return "#{name} must not set hostaddr" if database_hosts(options["hostaddr"]).any?
      return "#{name} must name one database host" unless hosts.one? && !hosts.first.start_with?("/")
    end
    configs.compact.each do |config|
      config = config.to_h.transform_keys(&:to_sym)
      options = config[:url].to_s.strip.empty? ? {} : conninfo(config[:url].to_s.strip)
      return "A Rails database configuration couldn't be read" unless options

      hosts = database_hosts(config[:host]) + database_hosts(options["host"])
      addresses = database_hosts(config[:hostaddr]) + database_hosts(options["hostaddr"])
      return "A Rails database configuration must not be on PRODUCTION_DATABASE_HOSTS" if production.intersect?(hosts + addresses)
      return "A Rails database configuration must not set hostaddr" if addresses.any?
    end
    nil
  end

  # Whether the p4.07 Staff Time History import (#841) may use the Phone
  # clock switch on a live practice company (ModuleSwitch): only in the
  # isolated Oregon rehearsal, with PRODUCTION_DATABASE_HOSTS set and none
  # of Payroll's databases on it (database_failure: its settings, every Rails
  # configuration and the connected one). Reads settings only; connects to
  # nothing, and anything it can't read answers false.
  def rehearsal_time_history_allowed?(env: ENV, database_config: nil)
    return false unless rehearsal?(env) && env["TAX_REHEARSAL_MODE"] == MODE
    return false if production_hosts(env).empty? || env["DATABASE_URL"].to_s.strip.empty? || routing_failure(env) || source_failure(env)

    configs = rails_database_configs
    configs << (database_config || connected_database_config)
    database_failure(env, configs).nil?
  rescue StandardError
    false
  end

  # Every Rails database configuration for this environment, hidden ones
  # (replicas, database_tasks: false) included.
  def rails_database_configs
    return [] unless active_record?

    ActiveRecord::Base.configurations.configs_for(env_name: Rails.env, include_hidden: true).map(&:configuration_hash)
  end

  # The configuration of the database this process is connected to, or nil
  # outside Rails.
  def connected_database_config
    ActiveRecord::Base.connection_db_config.configuration_hash if active_record?
  end

  def active_record?
    defined?(ActiveRecord::Base) && defined?(Rails) ? true : false
  end

  # Parsed libpq options for a URL or keyword string, or nil.
  def conninfo(url)
    PG::Connection.conninfo_parse(url.to_s).to_h { |option| [ option[:keyword], option[:val] ] }
  rescue PG::Error
    nil
  end

  # The hosts (or addresses) a host or hostaddr value names, each as
  # database_host compares it.
  def database_hosts(value)
    value.to_s.split(",").map { |host| database_host(host) }.reject(&:empty?)
  end

  # A host as PRODUCTION_DATABASE_HOSTS compares it: lowercase, without a
  # trailing DNS dot, and a Neon pooled host as its direct one.
  def database_host(host)
    StagingDatabasePolicy.endpoint_host(host.to_s.strip.sub(/\.+\z/, ""))
  end

  def production_hosts(env)
    database_hosts(env.fetch("PRODUCTION_DATABASE_HOSTS", ""))
  end

  def bucket(name)
    name.to_s.strip.downcase
  end

  def fail!(message)
    raise ConfigurationError, message
  end
end
