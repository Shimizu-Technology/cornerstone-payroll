# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "securerandom"
require "time"
require "uri"
require_relative "database_connection_timeouts"
require_relative "staging_database_policy"
require_relative "local_deployment/mail_events"

# DEPLOYMENT_ENV=local runs the production build (RAILS_ENV=production) on a
# developer machine: loopback databases and Redis, disk storage, mail written
# to files, a Clerk development instance and tenant hosts under a *.localhost
# root domain. It refuses to boot on a hosted platform, with live keys or with
# remote credentials, so a copied environment cannot turn a real service into
# a local one. Every outbound connection outside loopback and Clerk is refused.
# Errors contain setting names only; never URLs, recipients or secrets.
module LocalDeployment
  class ConfigurationError < StandardError; end

  HOSTED_MARKERS = %w[RENDER RENDER_SERVICE_ID RENDER_EXTERNAL_URL RENDER_GIT_COMMIT NETLIFY CI GITHUB_ACTIONS].freeze
  REMOTE_CREDENTIALS = %w[
    RESEND_API_KEY R2_ACCOUNT_ID R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_PUBLIC_URL R2_ENDPOINT
    BACKUP_S3_BUCKET BACKUP_S3_ACCESS_KEY_ID BACKUP_S3_SECRET_ACCESS_KEY BACKUP_S3_ENDPOINT
    TAX_DOCUMENTS_BUCKET TAX_QUARANTINE_BUCKET TAX_STORAGE_ACCESS_KEY_ID TAX_STORAGE_SECRET_ACCESS_KEY TAX_STORAGE_ENDPOINT
    TAX_BACKUP_S3_BUCKET TAX_BACKUP_S3_ACCESS_KEY_ID TAX_BACKUP_S3_SECRET_ACCESS_KEY TAX_BACKUP_S3_ENDPOINT
    UPLOAD_SCAN_BUCKET UPLOAD_SCAN_ACCESS_KEY_ID UPLOAD_SCAN_SECRET_ACCESS_KEY UPLOAD_SCAN_ENDPOINT UPLOAD_SCAN_CLAMAV_HOST
    AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY OPENROUTER_API_KEY CST_INGEST_URL CST_API_TOKEN CST_SHARED_SECRET
    WORKOS_API_KEY WORKOS_CLIENT_ID
  ].freeze
  DATABASE_SETTINGS = %w[
    DATABASE_URL RLS_DATABASE_URL MIGRATION_DATABASE_URL CACHE_DATABASE_URL QUEUE_DATABASE_URL CABLE_DATABASE_URL
    CACHE_MIGRATION_DATABASE_URL QUEUE_MIGRATION_DATABASE_URL CABLE_MIGRATION_DATABASE_URL
    MIGRATION_CACHE_DATABASE_URL MIGRATION_QUEUE_DATABASE_URL MIGRATION_CABLE_DATABASE_URL
  ].freeze
  REDIS_SETTINGS = %w[RACK_ATTACK_REDIS_URL].freeze
  DATABASE_SCHEMES = %w[postgres postgresql].freeze
  REDIS_SCHEMES = %w[redis rediss].freeze
  LOOPBACK_HOSTS = %w[localhost 127.0.0.1 ::1 [::1]].freeze
  ROOT_DOMAIN_PATTERN = /\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+localhost\z/
  CLERK_DEVELOPMENT_ISSUER = %r{\Ahttps://[a-z0-9-]+\.clerk\.accounts\.dev/?\z}
  CLERK_API_HOST = "api.clerk.com"
  # ops/local-prod's Clerk stub mode signs its own session tokens
  # (stub_session.py): this issuer, key ids starting with this prefix, keys
  # served from a clerk-stub.*.localhost host. ClerkTokenVerifier accepts them
  # only when clerk_stub? is true, and nothing else then.
  STUB_CLERK_ISSUER = "https://local-prod-stub.clerk.accounts.dev"
  STUB_KEY_ID_PREFIX = "stub-"
  LIVE_KEY = /\A(?:sk|pk)_live_/

  module_function

  def local?(env = ENV)
    env["DEPLOYMENT_ENV"] == "local"
  end

  def validate!(env: ENV)
    return true unless local?(env)

    hosted = HOSTED_MARKERS.select { |name| env[name].to_s.strip != "" }
    fail!("DEPLOYMENT_ENV=local is refused on a hosted platform or CI (#{hosted.join(', ')})") if hosted.any?
    live = env.select { |_name, value| value.to_s.strip.match?(LIVE_KEY) }.keys.sort
    fail!("DEPLOYMENT_ENV=local is refused with live keys (#{live.join(', ')})") if live.any?
    remote = REMOTE_CREDENTIALS.select { |name| env[name].to_s.strip != "" }
    fail!("Remove #{remote.join(', ')} for DEPLOYMENT_ENV=local") if remote.any?
    scanner = env["UPLOAD_SCANNER"].to_s.strip.downcase
    unless scanner.empty? || scanner == "noop"
      fail!("Remove UPLOAD_SCANNER or set UPLOAD_SCANNER=noop for DEPLOYMENT_ENV=local")
    end

    fail!("DEPLOYMENT_ENV=local requires AUTH_ENABLED=true") unless env.fetch("AUTH_ENABLED", "true") == "true"
    fail!("LOCAL_CLERK_MODE must be stub or unset") unless [ "", "stub" ].include?(env["LOCAL_CLERK_MODE"].to_s)
    fail!("DEPLOYMENT_ENV=local requires CLERK_SECRET_KEY (sk_test_)") unless env["CLERK_SECRET_KEY"].to_s.start_with?("sk_test_")
    if env["CLERK_PUBLISHABLE_KEY"].to_s != "" && !env["CLERK_PUBLISHABLE_KEY"].start_with?("pk_test_")
      fail!("DEPLOYMENT_ENV=local requires CLERK_PUBLISHABLE_KEY (pk_test_)")
    end
    fail!("DEPLOYMENT_ENV=local requires a Clerk development CLERK_ISSUER") unless env["CLERK_ISSUER"].to_s.match?(CLERK_DEVELOPMENT_ISSUER)
    unless env["ACTIVE_STORAGE_SERVICE"] == "local" && env["R2_STORAGE_BACKEND"] == "local"
      fail!("DEPLOYMENT_ENV=local requires ACTIVE_STORAGE_SERVICE=local and R2_STORAGE_BACKEND=local")
    end
    fail!("DEPLOYMENT_ENV=local requires an absolute LOCAL_MAIL_CAPTURE_DIR") unless env["LOCAL_MAIL_CAPTURE_DIR"].to_s.start_with?("/")
    if env["LOCAL_STORAGE_ROOT"].to_s != "" && !env["LOCAL_STORAGE_ROOT"].start_with?("/")
      fail!("LOCAL_STORAGE_ROOT must be an absolute path")
    end

    root = tenant_root_domain(env)
    fail!("DEPLOYMENT_ENV=local requires TENANT_ROOT_DOMAIN under .localhost") unless root
    https_port(env)
    validate_database_routing!(env)
    fail!("FRONTEND_URL must be a local HTTPS origin") unless local_origin?(env["FRONTEND_URL"], env)
    %w[CORS_ORIGINS CLERK_AUTHORIZED_PARTIES].each do |name|
      origins = env.fetch(name, "").split(",").map(&:strip).reject(&:empty?)
      fail!("#{name} must list only local HTTPS origins") unless origins.all? { |origin| local_origin?(origin, env) }
    end
    true
  end

  # The tenant root domain on this machine, e.g. "cornerstone.localhost". nil
  # outside local mode, so hosted services always use the production domain.
  def tenant_root_domain(env = ENV)
    return unless local?(env)

    value = env["TENANT_ROOT_DOMAIN"].to_s.downcase
    value if value.match?(ROOT_DOMAIN_PATTERN)
  end

  # Browsers include a non-default port in Origin, so tenant origins carry it.
  def https_port(env = ENV)
    return 443 unless local?(env)

    port = Integer(env.fetch("LOCAL_HTTPS_PORT", "443").to_s, 10)
    fail!("LOCAL_HTTPS_PORT must be 443 or 1024-65535") unless port == 443 || port.between?(1024, 65_535)
    port
  rescue ArgumentError
    fail!("LOCAL_HTTPS_PORT must be 443 or 1024-65535")
  end

  def port_suffix(env = ENV)
    port = https_port(env)
    port == 443 ? "" : ":#{port}"
  end

  # An exact HTTPS origin under the local tenant root domain and port.
  def local_origin?(value, env = ENV)
    root = tenant_root_domain(env)
    return false unless root

    uri = URI.parse(value.to_s)
    host = uri.host.to_s.downcase
    uri.is_a?(URI::HTTPS) && uri.port == https_port(env) && uri.userinfo.nil? && [ "", "/" ].include?(uri.path) &&
      uri.query.nil? && uri.fragment.nil? && (host == root || host.end_with?(".#{root}"))
  rescue URI::InvalidURIError
    false
  end

  # libpq also routes through PG* settings and URL parameters, so a loopback
  # URL alone proves nothing. DATABASE_URL is required: without it libpq
  # would fall back to those settings.
  def validate_database_routing!(env)
    StagingDatabasePolicy::ROUTING_ENV.each do |name|
      next if env[name].to_s.empty? || (name == "PGOPTIONS" && env[name] == DatabaseConnectionTimeouts::PG_OPTIONS)

      fail!("Remove #{name}: database routing overrides are refused for DEPLOYMENT_ENV=local")
    end
    fail!("DEPLOYMENT_ENV=local requires DATABASE_URL") if env["DATABASE_URL"].to_s.strip.empty?
    DATABASE_SETTINGS.each do |name|
      next if env[name].to_s.empty? || loopback_url?(env[name])

      fail!("#{name} must point at a loopback service for DEPLOYMENT_ENV=local")
    end
    REDIS_SETTINGS.each do |name|
      next if env[name].to_s.empty? || loopback_url?(env[name], schemes: REDIS_SCHEMES)

      fail!("#{name} must point at a loopback service for DEPLOYMENT_ENV=local")
    end
  end

  # One loopback host, or one Unix socket directory given as ?host=/path,
  # with no parameter that sends libpq anywhere else.
  def loopback_url?(value, schemes: DATABASE_SCHEMES)
    uri = URI.parse(value.to_s)
    return false unless schemes.include?(uri.scheme.to_s.downcase)

    pairs = URI.decode_www_form(uri.query.to_s).map { |name, setting| [ name.downcase, setting ] }
    pairs.each do |name, setting|
      next unless StagingDatabasePolicy::ROUTING_PARAMETERS.include?(name)
      return false unless name == "options" && setting == DatabaseConnectionTimeouts::PG_OPTIONS
    end
    sockets = pairs.select { |name, _| name == "host" }.map(&:last)
    host = uri.host.to_s.downcase
    if host.empty?
      sockets.size == 1 && sockets.first.start_with?("/") && !sockets.first.include?(",")
    else
      sockets.empty? && LOOPBACK_HOSTS.include?(host)
    end
  rescue URI::InvalidURIError, ArgumentError
    false
  end

  # Loopback (any port, including *.localhost) and the Clerk development
  # instance over TLS. Nothing else leaves the machine. With
  # LOCAL_CLERK_MODE=stub (ops/local-prod's Clerk stub mode), not Clerk either.
  def outbound_allowed?(host, port, ssl, env: ENV)
    host = host.to_s.downcase.delete_suffix(".")
    return true if LOOPBACK_HOSTS.include?(host) || host == "localhost" || host.end_with?(".localhost")
    return false if clerk_stub?(env)

    clerk_hosts = [ CLERK_API_HOST, (URI.parse(env["CLERK_ISSUER"].to_s).host.to_s.downcase if env["CLERK_ISSUER"].to_s.match?(CLERK_DEVELOPMENT_ISSUER)) ].compact
    ssl && port == 443 && clerk_hosts.include?(host)
  rescue URI::InvalidURIError
    false
  end

  def clerk_stub?(env = ENV)
    local?(env) && env["LOCAL_CLERK_MODE"] == "stub"
  end

  # Writes each message as one JSON file instead of sending it. Attachments
  # are kept as bytes under attachments/<message_id>/, each with its SHA-256,
  # and every recipient gets a captured event in events.jsonl (MailEvents).
  def capture_mail!(payload, options: {}, env: ENV)
    # Joins the sender's message, or opens one, so the capture file and every
    # recipient's event share one message_id.
    MailEvents.message(channel: "mail_transport") { write_capture(payload, options, env) }
  end

  def write_capture(payload, options, env)
    dir = env.fetch("LOCAL_MAIL_CAPTURE_DIR")
    FileUtils.mkdir_p(dir, mode: 0o700)
    id = "local-#{Time.now.utc.strftime('%Y%m%dT%H%M%S%6N')}-#{SecureRandom.hex(4)}"
    message_id = MailEvents.current_message_id || "msg-#{SecureRandom.hex(8)}"
    message = payload.to_h.transform_keys(&:to_s)
    message["message_id"] = message_id
    message["attachments"] = Array(message["attachments"]).each_with_index.map do |attachment, index|
      store_attachment(dir, message_id, id, index, attachment.to_h.transform_keys(&:to_s))
    end
    message["idempotency_key"] = options[:idempotency_key] if options[:idempotency_key]
    message["captured_at"] = Time.now.utc.iso8601(6)
    File.open(File.join(dir, "#{id}.json"), File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(JSON.pretty_generate(message)) }
    %w[to cc bcc].flat_map { |key| Array(message[key]) }.uniq.each do |recipient|
      MailEvents.record("captured", recipient: recipient, capture_id: id)
    end
    { "id" => id, "local_captured" => true, "message_id" => message_id }
  end

  # The exact bytes the transport would have sent (a byte array, or a string
  # as given), under attachments/<message_id>/<capture id>-<n>-<name>.
  def store_attachment(dir, message_id, capture_id, index, attachment)
    content = attachment["content"]
    bytes = content.is_a?(Array) ? content.pack("C*") : content.to_s.b
    name = File.basename(attachment["filename"].to_s).gsub(/[^A-Za-z0-9._-]/, "_").presence || "attachment"
    relative = File.join("attachments", message_id, "#{capture_id}-#{index}-#{name}")
    FileUtils.mkdir_p(File.join(dir, File.dirname(relative)), mode: 0o700)
    File.open(File.join(dir, relative), File::WRONLY | File::CREAT | File::EXCL, 0o600, binmode: true) { |file| file.write(bytes) }
    { "filename" => attachment["filename"], "bytes" => bytes.bytesize, "sha256" => Digest::SHA256.hexdigest(bytes), "path" => relative }
  end

  def fail!(message)
    raise ConfigurationError, message
  end
end
