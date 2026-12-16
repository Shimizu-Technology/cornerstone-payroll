# frozen_string_literal: true

require "net/http"

module EmployeeLinks
  # Whether a company's web address (<slug>.shimizu-technology.com) actually
  # opens the employee app. Turning the address on only sets
  # subdomain_enabled; DNS, the Netlify alias and Clerk's allowed subdomains
  # are set up by hand (docs/CLIENT_SUBDOMAIN_ACTIVATION.md). Until they are,
  # an invite link would point at a dead host, so invites wait for this check
  # (AppUrl.require_live_address!, AppUrl.link_origin_for). Firm staff are
  # told to ask Shimizu Technology; client managers are told Cornerstone
  # (AppUrl.client_message_for).
  #
  # The check is an HTTPS GET of the host's home page: DNS must resolve, TLS
  # must verify, and the page must be the employee app's HTML shell
  # (web/build/employee-html.ts). One try, no retry, 5 seconds in all.
  # The answer is kept in this process's memory (RequestPathCache), longer
  # once the address is live. The host comes from a validated slug and our
  # own root domain, never from user input. Only hosted production checks;
  # tests, staging and a local production copy treat an enabled address as live.
  module SubdomainReadiness
    class NotTheApp < StandardError; end

    MARKER = "<title>Employee app</title>"
    LIVE_TTL = 1.hour
    NOT_LIVE_TTL = 5.minutes
    OPEN_TIMEOUT = 2
    READ_TIMEOUT = 2
    MAX_BODY_BYTES = 64.kilobytes
    # Read timeouts are per read; this bounds a page that trickles in.
    DEADLINE_SECONDS = 5
    CACHE_PREFIX = "employee-subdomain-ready"
    NETWORK_ERRORS = [ Timeout::Error, SystemCallError, SocketError, EOFError, IOError, OpenSSL::SSL::SSLError,
                       Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error, NotTheApp ].freeze

    module_function

    # Remembered per company and host, so a slug that moves to another
    # company never inherits the old one's answer.
    def ready?(company)
      slug = company.subdomain_slug
      return false unless valid_slug?(slug)
      return true unless probing?

      key = "#{CACHE_PREFIX}/#{company.id}/#{TenantSubdomainRegistry.tenant_host(slug)}"
      cached = RequestPathCache.store.read(key)
      return cached unless cached.nil?

      ready = probe(slug)
      RequestPathCache.store.write(key, ready, expires_in: ready ? LIVE_TTL : NOT_LIVE_TTL)
      ready
    rescue StagingOutboundPolicy::ConfigurationError
      # An unreadable DEPLOYMENT_ENV fails closed: not live, so invites wait.
      false
    end

    # Staging can't reach outside hosts (StagingOutboundPolicy) and mustn't
    # check production's, so it checks nothing, as EmployeeAppSwitch::Enforcement
    # does. Raises StagingOutboundPolicy::ConfigurationError for a bad DEPLOYMENT_ENV.
    def probing?(env: ENV, environment: Rails.env)
      environment.production? && !LocalDeployment.local?(env) && !StagingOutboundPolicy.staging?(env)
    end

    def remaining(deadline)
      deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def valid_slug?(slug)
      slug.is_a?(String) && TenantSubdomainRegistry::SLUG_PATTERN.match?(slug) &&
        !TenantSubdomainRegistry::RESERVED_SLUGS.include?(slug)
    end

    def probe(slug)
      return false unless valid_slug?(slug)

      uri = URI("#{TenantSubdomainRegistry.tenant_origin(slug)}/")
      body = +""
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DEADLINE_SECONDS
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT,
        ssl_timeout: OPEN_TIMEOUT, write_timeout: OPEN_TIMEOUT, max_retries: 0) do |http|
        # Every phase counts against one overall deadline, not just each read.
        left = remaining(deadline)
        raise NotTheApp unless left.positive?

        http.read_timeout = [ READ_TIMEOUT, left ].min
        http.request(Net::HTTP::Get.new(uri, "Accept" => "text/html")) do |response|
          # A redirect (to the main site, a parking page) or an error page isn't the app.
          raise NotTheApp unless response.code == "200"

          response.read_body do |chunk|
            body << chunk
            left = remaining(deadline)
            raise NotTheApp if body.bytesize > MAX_BODY_BYTES || !left.positive?

            http.read_timeout = [ READ_TIMEOUT, left ].min
          end
        end
      end
      body.include?(MARKER)
    rescue *NETWORK_ERRORS => error
      Rails.logger.info("[subdomain_readiness] #{slug} not live: #{error.class}")
      false
    end
  end
end
