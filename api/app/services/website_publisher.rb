# frozen_string_literal: true

# Vendor-agnostic seam for the outage-proof static Website host (#989).
#
# Every adapter answers the same six calls, keyed by a site's immutable
# site_host_label:
#   deploy(site_key:, primary_host:, files:, on_created: nil)
#                                                  -> Deploy (atomic: the new
#                                                     bundle goes live whole or not at all;
#                                                     on_created hears the deploy ID as
#                                                     soon as the host accepts it)
#   restore(site_key:, deploy_id:)                 -> Deploy (re-points the site at
#                                                     an earlier deploy)
#   unpublish(site_key:)                           -> true (idempotent)
#   attach_domain(site_key:, primary_host:, hostname:) -> :pending | :active
#   domain_ssl_status(site_key:, hostname:)        -> :pending | :active | :failed
#   detach_domain(site_key:, hostname:)            -> true (idempotent)
#
# Configuration comes strictly from ENV (no domain literals in code):
#   WEBSITE_PUBLISHER           netlify (production) or memory (development/test only)
#   WEBSITE_PUBLIC_API_ORIGIN   https:// origin the static forms post to
#   TENANT_SITES_BASE_DOMAIN    base for <site_host_label>.sites.<domain>
# plus the provider's own settings (see WebsitePublisher::Netlify).
#
# When anything is missing the adapter is WebsitePublisher::Unconfigured,
# which refuses every call with NotConfigured, so a dark or half-configured
# environment never silently "publishes".
module WebsitePublisher
  # deploy_id names the host deploy a failure belongs to, when one exists.
  class Error < StandardError
    attr_reader :deploy_id

    def initialize(message = nil, deploy_id: nil)
      @deploy_id = deploy_id
      super(message)
    end
  end
  # The host isn't configured; nothing was sent anywhere.
  class NotConfigured < Error; end
  # The host refused the request; retrying the same request won't help.
  class DeployFailed < Error; end
  # The host was unreachable, rate limited, or failed on its side; retry later.
  class Transient < Error; end
  # The host is rate limiting; it turned the request away unprocessed.
  class RateLimited < Transient; end
  # The site or deploy no longer exists on the host.
  class NotFound < Error; end
  # Another site on the host already serves this hostname.
  class DomainConflict < Error; end
  # A deploy may exist on the host but didn't finish in time, its status
  # couldn't be read, or the request creating it got no clear answer. It may
  # still go live on the host, so nothing retries it automatically (#1332):
  # an operator checks the host first.
  class DeployUnconfirmed < Error
    def initialize(deploy_id, detail)
      message = if deploy_id
        "The static host accepted deploy #{deploy_id} but it didn't finish (#{detail}). " \
          "Check that deploy's status on the host before publishing again."
      else
        "The static host gave no clear answer to the deploy request (#{detail}), so it may or may not have accepted it. " \
          "Check the site's deploys on the host before publishing again."
      end
      super(message, deploy_id: deploy_id)
    end
  end

  Deploy = Data.define(:deploy_id, :deploy_url)

  PROVIDERS = %w[netlify memory].freeze
  DEV_ONLY_PROVIDERS = %w[memory].freeze
  SSL_STATES = %i[pending active failed].freeze

  @adapter_override = nil

  class << self
    # Tests inject an adapter for the duration of a block.
    def with_adapter(adapter)
      previous = @adapter_override
      @adapter_override = adapter
      yield
    ensure
      @adapter_override = previous
    end

    def adapter(env: ENV)
      return @adapter_override if @adapter_override

      failure = configuration_failure(env: env)
      return Unconfigured.new(failure) if failure

      case provider(env)
      when "netlify" then Netlify.new(env: env)
      when "memory" then Memory.shared
      end
    end

    def configured?(env: ENV)
      configuration_failure(env: env).nil?
    end

    # A plain-English reason publishing is unavailable, or nil when ready.
    # An injected adapter still needs the base domain and API origin, since
    # the bundle itself depends on them.
    def configuration_failure(env: ENV)
      unless @adapter_override
        name = provider(env)
        return "No static website host is configured." if name.nil?
        return "The configured static website host isn't supported." unless PROVIDERS.include?(name)
        if DEV_ONLY_PROVIDERS.include?(name) && !(Rails.env.development? || Rails.env.test?)
          return "The in-memory website host only runs in development and test."
        end
        if name == "netlify" && (failure = Netlify.configuration_failure(env: env))
          return failure
        end
      end
      return "The base domain for published sites isn't configured." unless WebsiteHostRegistry.configured?(env: env)
      return "The public form API origin isn't configured." unless public_api_origin(env: env)

      nil
    end

    def provider(env = ENV)
      env["WEBSITE_PUBLISHER"].to_s.strip.downcase.presence
    end

    # The https:// origin (scheme, host, optional port; no path) that a
    # published bundle's forms post to.
    def public_api_origin(env: ENV)
      https_origin(env["WEBSITE_PUBLIC_API_ORIGIN"])
    end

    def https_origin(raw)
      value = raw.to_s.strip.delete_suffix("/")
      return nil if value.empty?

      uri = URI.parse(value)
      return nil unless uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.nil?
      return nil unless uri.path.to_s.empty? && uri.query.nil? && uri.fragment.nil?
      return nil unless WebsiteHostRegistry::BASE_DOMAIN_PATTERN.match?(uri.host.downcase)

      port = uri.port == URI::HTTPS::DEFAULT_PORT ? "" : ":#{uri.port}"
      "https://#{uri.host.downcase}#{port}"
    rescue URI::InvalidURIError, URI::InvalidComponentError
      nil
    end
  end
end
