require "active_support/core_ext/integer/time"

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.

  # Code is not reloaded between requests.
  config.enable_reloading = false

  # Eager load code on boot for better performance and memory savings (ignored by Rake tasks).
  config.eager_load = true

  # Full error reports are disabled.
  config.consider_all_requests_local = false

  # Cache assets for far-future expiry since they are all digest stamped, and
  # include default security headers because ActionDispatch::Static bypasses
  # ActionController response defaults (covers public/robots.txt and any static files).
  config.public_file_server.headers = Api::Application::PUBLIC_FILE_SECURITY_HEADERS.merge(
    "cache-control" => "public, max-age=#{1.year.to_i}"
  )

  # Enable serving of images, stylesheets, and JavaScripts from an asset server.
  # config.asset_host = "http://assets.example.com"

  # Payroll documents must survive application container replacement. R2 is the
  # production default; explicitly opt into :local only for a controlled,
  # persistent-volume deployment.
  config.active_storage.service = ENV.fetch("ACTIVE_STORAGE_SERVICE", "r2").to_sym

  # Assume all access to the app is happening through a SSL-terminating reverse proxy.
  config.assume_ssl = ENV.fetch("FORCE_SSL", "true").to_s.downcase == "true"

  # Force all access to the app over SSL, use Strict-Transport-Security, and use secure cookies.
  config.force_ssl = ENV.fetch("FORCE_SSL", "true").to_s.downcase == "true"

  # Skip http-to-https redirect for the default health check endpoint.
  # config.ssl_options = { redirect: { exclude: ->(request) { request.path == "/up" } } }

  # Log to STDOUT with the current request id as a default log tag. The Tax
  # migration rehearsal (DEPLOYMENT_ENV=rehearsal, RehearsalDeployment) logs
  # to STDERR from boot on, so its STDOUT holds only the report's JSON.
  config.log_tags = [ :request_id ]
  config.logger   = ActiveSupport::TaggedLogging.logger(ENV["DEPLOYMENT_ENV"] == "rehearsal" ? STDERR : STDOUT)

  # Change to "debug" to log everything (including potentially personally-identifiable information!).
  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")

  # Prevent health checks from clogging up the logs.
  config.silence_healthcheck_path = "/up"

  # Don't log any deprecations.
  config.active_support.report_deprecations = false

  use_solid_cache = ENV.fetch("USE_SOLID_CACHE", "true").to_s.downcase == "true"
  use_solid_queue = ENV.fetch("USE_SOLID_QUEUE", "true").to_s.downcase == "true"

  # Payroll exports, reminders, and document processing must not disappear when
  # a web process restarts. In-process fallbacks require an explicit opt-out.
  config.cache_store = use_solid_cache ? :solid_cache_store : :memory_store
  config.active_job.queue_adapter = use_solid_queue ? :solid_queue : :async
  config.solid_queue.connects_to = { database: { writing: :queue } } if use_solid_queue

  config.action_mailer.raise_delivery_errors = true

  # Set host to be used by links generated in mailer templates.
  frontend_uri = URI.parse(ENV.fetch("FRONTEND_URL", "https://payroll.example.com"))
  config.action_mailer.default_url_options = {
    host: frontend_uri.host,
    protocol: frontend_uri.scheme
  }.compact
  config.action_mailer.default_url_options[:port] = frontend_uri.port unless [ 80, 443 ].include?(frontend_uri.port)

  # Specify outgoing SMTP server. Remember to add smtp/* credentials via bin/rails credentials:edit.
  # config.action_mailer.smtp_settings = {
  #   user_name: Rails.application.credentials.dig(:smtp, :user_name),
  #   password: Rails.application.credentials.dig(:smtp, :password),
  #   address: "smtp.example.com",
  #   port: 587,
  #   authentication: :plain
  # }

  # Enable locale fallbacks for I18n (makes lookups for any locale fall back to
  # the I18n.default_locale when a translation cannot be found).
  config.i18n.fallbacks = true

  # Do not dump schema after migrations.
  config.active_record.dump_schema_after_migration = false

  # Only use :id for inspections in production.
  config.active_record.attributes_for_inspect = [ :id ]

  # Enable DNS rebinding protection and other `Host` header attacks.
  # config.hosts = [
  #   "example.com",     # Allow requests from example.com
  #   /.*\.example\.com/ # Allow requests from subdomains like `www.example.com`
  # ]
  #
  # Skip DNS rebinding protection for the default health check endpoint.
  # config.host_authorization = { exclude: ->(request) { request.path == "/up" } }
end
