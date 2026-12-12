# frozen_string_literal: true

require "net/http"

module EmployeeLinks
  # Whether a company's web address (<slug>.shimizu-technology.com) actually
  # opens the employee app. Turning the address on only sets
  # subdomain_enabled; DNS, the Netlify alias and Clerk's allowed subdomains
  # are set up by hand (docs/CLIENT_SUBDOMAIN_ACTIVATION.md). Until they are,
  # links built with the address would point at a dead host, so AppUrl uses
  # it only once this check passes.
  #
  # The check is an HTTPS GET of the host's home page: DNS must resolve, TLS
  # must verify, and the page must be the employee app's HTML shell
  # (web/build/employee-html.ts). The answer is cached, for longer once the
  # address is live. The host is built from a validated slug and our own root
  # domain, never from user input. Only hosted production probes; tests and a
  # local production copy treat an enabled address as live, as before.
  module SubdomainReadiness
    MARKER = "<title>Employee app</title>"
    LIVE_TTL = 1.hour
    NOT_LIVE_TTL = 5.minutes
    OPEN_TIMEOUT = 3
    READ_TIMEOUT = 3
    MAX_BODY_BYTES = 64.kilobytes
    CACHE_PREFIX = "employee-subdomain-ready"

    module_function

    def ready?(slug)
      return true unless probing?

      key = "#{CACHE_PREFIX}/#{slug}"
      cached = Rails.cache.read(key)
      return cached unless cached.nil?

      ready = probe(slug)
      Rails.cache.write(key, ready, expires_in: ready ? LIVE_TTL : NOT_LIVE_TTL)
      ready
    end

    def probing?
      Rails.env.production? && !LocalDeployment.local?
    end

    def probe(slug)
      uri = URI("#{TenantSubdomainRegistry.tenant_origin(slug)}/")
      status = nil
      body = +""
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT,
        ssl_timeout: OPEN_TIMEOUT) do |http|
        http.request(Net::HTTP::Get.new(uri, "Accept" => "text/html")) do |response|
          status = response.code.to_i
          response.read_body { |chunk| body << chunk if body.bytesize < MAX_BODY_BYTES }
        end
      end
      # A redirect (to the main site, a parking page) isn't the app.
      status == 200 && body.include?(MARKER)
    rescue StandardError => error
      # DNS, TLS, timeouts and refused connections all mean "not live yet".
      Rails.logger.info("[subdomain_readiness] #{slug} not live: #{error.class}")
      false
    end
  end
end
