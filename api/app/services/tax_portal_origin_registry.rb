# frozen_string_literal: true

class TaxPortalOriginRegistry
  HOST_LABEL_PATTERN = /\A(?!xn--)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  BASE_DOMAIN_PATTERN = /\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  PORTAL_PATH = %r{\A/api/v1/tax_portal/}
  AUTH_ME_PATH = %r{\A/api/v1/auth/me/?\z}
  AUTH_ME_METHODS = %w[GET HEAD OPTIONS].freeze
  BRANDING_PATH = %r{\A/api/v1/public/tax_portal_branding/?\z}
  BRANDING_METHODS = %w[GET HEAD OPTIONS].freeze
  CACHE_TTL = 45.seconds

  @cache_version = 0
  CACHE_VERSION_LOCK = Mutex.new
  PATTERNS_LOCK = Mutex.new

  class << self
    # Reads the Tax Client Portal base domain strictly from ENV["TAX_PORTAL_BASE_DOMAIN"].
    # Returns nil (leaving the registry inert) when unset or malformed.
    def base_domain(env: ENV)
      raw = env["TAX_PORTAL_BASE_DOMAIN"].to_s.strip.downcase
      return nil if raw.empty?
      return nil unless BASE_DOMAIN_PATTERN.match?(raw)

      raw
    end

    def configured?(env: ENV)
      base_domain(env: env).present?
    end

    def valid_label?(label)
      label.is_a?(String) && HOST_LABEL_PATTERN.match?(label) && !TenantSubdomainRegistry::RESERVED_SLUGS.include?(label)
    end

    def portal_host(label, env: ENV)
      return nil unless valid_label?(label)

      domain = base_domain(env: env)
      return nil unless domain

      "#{label}.portal.#{domain}"
    end

    # Browsers include a non-default port in Origin (e.g. under DEPLOYMENT_ENV=local).
    def portal_origin(label, env: ENV)
      host = portal_host(label, env: env)
      return nil unless host

      "https://#{host}#{LocalDeployment.port_suffix(env)}"
    end

    def host_pattern(env: ENV)
      patterns(env: env)&.fetch(:host)
    end

    def origin_pattern(env: ENV)
      patterns(env: env)&.fetch(:origin)
    end

    def portal_origin_pattern(env: ENV)
      patterns(env: env)&.fetch(:portal_origin)
    end

    # Recognizes exact and malformed variants of Tax Client Portal origins so
    # they can never fall back to static CORS origins or pass through Payroll
    # token verification unchecked.
    def portal_origin?(origin, env: ENV)
      return false unless origin.is_a?(String)

      pattern = portal_origin_pattern(env: env)
      return false unless pattern

      origin.strip.match(pattern)&.[](1).present?
    end

    def portal_shaped_origin?(origin, env: ENV)
      pattern = origin_pattern(env: env)
      return false unless pattern

      label = pattern.match(origin.to_s)&.[](1)
      valid_label?(label)
    end

    def allowed_origin?(origin, env: ENV)
      enabled_origin_organization_id(origin, env: env).present?
    end

    def enabled_origin_organization_id(origin, env: ENV)
      return nil unless origin.is_a?(String)

      pattern = origin_pattern(env: env)
      return nil unless pattern

      enabled_organization_id(origin.match(pattern)&.[](1))
    end

    def invalidate!
      CACHE_VERSION_LOCK.synchronize { @cache_version += 1 }
    end

    private

    def patterns(env: ENV)
      domain = base_domain(env: env)
      return nil unless domain

      key = [ domain, LocalDeployment.port_suffix(env) ].freeze
      PATTERNS_LOCK.synchronize do
        cached = @patterns
        return cached.last if cached&.first == key

        root = Regexp.escape(key.first)
        port = Regexp.escape(key.last)
        built = {
          host: /\A([a-z0-9-]+)\.portal\.#{root}\z/,
          origin: /\Ahttps:\/\/([a-z0-9-]+)\.portal\.#{root}#{port}\z/,
          portal_origin: %r{\Ahttps?://(?:[^/?#@]*@)?([^./?#:]+)\.portal\.#{root}\.?(?=[:/?#]|\z)}i
        }.freeze
        @patterns = [ key, built ].freeze
        built
      end
    end

    def enabled_organization_id(label)
      return nil unless valid_label?(label)

      version = CACHE_VERSION_LOCK.synchronize { @cache_version.to_s }
      organizations_by_label = RequestPathCache.store.fetch("tax-portal-origins", version: version, expires_in: CACHE_TTL) do
        TenantScope.as_system(reason: "Load active Tax Client Portal origin registry") do
          Organization.uncached do
            Organization.active
              .where.not(portal_host_label: nil)
              .joins(:organization_module_switches)
              .merge(OrganizationModuleSwitch.for_key(OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY).open)
              .pluck("organizations.portal_host_label", "organizations.id")
              .to_h
          end
        end
      end
      organizations_by_label[label]
    end
  end
end
