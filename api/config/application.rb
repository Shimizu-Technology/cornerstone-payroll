require_relative "boot"
require_relative "../lib/canonical_proxy_headers"
require_relative "../lib/write_maintenance"
require_relative "../lib/practice_pass_no_store"

# Load environment variables from .env. A local production copy
# (DEPLOYMENT_ENV=local, ops/local-prod) and the Tax migration rehearsal
# (DEPLOYMENT_ENV=rehearsal) take their settings only from their own
# environment, never a developer's .env.
require "dotenv"
Dotenv.load unless %w[local rehearsal].include?(ENV["DEPLOYMENT_ENV"])
require "ipaddr"

require "rails"
# Pick the frameworks you want:
require "active_model/railtie"
require "active_job/railtie"
require "active_record/railtie"
require "active_storage/engine"
require "action_controller/railtie"
require "action_mailer/railtie"
require_relative "../lib/process_role"
require "action_mailbox/engine" if ProcessRole.current == ProcessRole::ALL
require "action_text/engine"
require "action_view/railtie"
require "action_cable/engine"
# require "rails/test_unit/railtie"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)
require_relative "../lib/multipart_upload_body_limit"
require_relative "../lib/public_tax_intake_body_limit"

module Api
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.1

    # No Active Storage variants are generated; logo variants use ruby-vips directly.
    config.active_storage.variant_processor = :disabled

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets tasks])
    require_relative "../lib/w9_request_privacy"
    config.middleware.insert_before Rails::Rack::Logger, W9RequestPrivacy

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    # config.time_zone = "Central Time (US & Canada)"
    # config.eager_load_paths << Rails.root.join("extras")

    # Only loads a smaller set of middleware suitable for API only apps.
    # Middleware like session, flash, cookies can be added back manually.
    # Skip views, helpers and assets when generating a new resource.
    config.api_only = true

    # ActionDispatch::Static bypasses ActionController default response headers,
    # so static files under public/ (such as robots.txt) need explicit security
    # headers configured on public_file_server.
    PUBLIC_FILE_SECURITY_HEADERS = {
      "x-content-type-options" => "nosniff",
      "x-frame-options" => "DENY",
      "x-permitted-cross-domain-policies" => "none",
      "referrer-policy" => "no-referrer"
    }.freeze
    config.public_file_server.headers = PUBLIC_FILE_SECURITY_HEADERS.dup

    # Framework routes are part of the legacy `all` surface.
    config.active_storage.draw_routes = false if ProcessRole.current != ProcessRole::ALL
    config.action_cable.mount_path = nil if ProcessRole.current == ProcessRole::EMPLOYEE_WEB

    # Run after initializer middleware registrations (including CORS) so this
    # remains outermost, before Rails logging and either client-IP resolver.
    initializer "canonical_proxy_headers", after: :load_config_initializers, before: :build_middleware_stack do |app|
      app.middleware.insert_before 0, CanonicalProxyHeaders
    end

    # Address, device, request id and collected changes for the activity log.
    require_relative "../lib/audit_request_context"
    config.middleware.insert_after ActionDispatch::RemoteIp, AuditRequestContext

    # Preserve CORS and the request ID. Gate before the logger can print signed paths.
    config.middleware.insert_after ActionDispatch::RequestId, WriteMaintenance
    # Before WriteMaintenance, so its refusals are covered too.
    config.middleware.insert_before WriteMaintenance, PracticePassNoStore
    # After CORS, so a refused body is still readable by the browser.
    # Anonymous public tax intake questionnaires are capped at 64 KB before
    # parsing, ahead of MultipartUploadBodyLimit's larger upload budgets (#987).
    config.middleware.insert_after WriteMaintenance, PublicTaxIntakeBodyLimit
    config.middleware.insert_after PublicTaxIntakeBodyLimit, MultipartUploadBodyLimit

    trusted_proxy_cidrs = ENV.fetch("TRUSTED_PROXY_CIDRS", "")
                               .split(",")
                               .map(&:strip)
                               .reject(&:empty?)
    config.action_dispatch.trusted_proxies = trusted_proxy_cidrs.map { |cidr| IPAddr.new(cidr) } if trusted_proxy_cidrs.any?

    cable_origins = ENV.fetch("CORS_ORIGINS", "")
                       .split(",")
                       .map(&:strip)
                       .reject(&:empty?)
    config.action_cable.allowed_request_origins = cable_origins if cable_origins.any?
  end
end
