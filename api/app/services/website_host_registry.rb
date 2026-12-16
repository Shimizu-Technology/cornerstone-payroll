# frozen_string_literal: true

# Environment-driven host registry and resolver for Universal Website sites (#986).
# Reads TENANT_SITES_BASE_DOMAIN strictly from ENV (zero hardcoded domain literals).
class WebsiteHostRegistry
  HOST_LABEL_PATTERN = /\A(?!xn--)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  BASE_DOMAIN_PATTERN = /\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  CUSTOM_HOSTNAME_PATTERN = /\A(?:(?!xn--)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+(?!xn--)[a-z]{2,63}\z/
  PRIVATE_HOST_SUFFIXES = %w[localhost local localdomain internal lan home.arpa].freeze
  MAX_HOSTNAME_LENGTH = 253
  # Public Website forms (#988): anonymous, credential-free POSTs from a
  # published site host or verified custom domain.
  PUBLIC_FORMS_PATH = %r{\A/api/v1/public/website_forms/?\z}
  PUBLIC_FORMS_METHODS = %w[POST OPTIONS].freeze
  PUBLIC_FORMS_CAPABILITY = "public_forms"
  # Public Personal Tax Intake (#987): tenant_domain_resolve's capability for
  # an organization site whose org.tax_practice.public_intake switch is on,
  # and the only paths that accept such a site origin's non-credentialed CORS.
  TAX_INTAKE_CAPABILITY = "tax_public_intake"
  TAX_INTAKE_PATH = %r{\A/api/v1/public/tax_intake/submissions(?:/\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/documents)?/?\z}
  TAX_INTAKE_METHODS = %w[POST].freeze
  # The snapshot of public hosts both answer CORS from.
  PUBLIC_HOSTS_CAPABILITIES = [ PUBLIC_FORMS_CAPABILITY, TAX_INTAKE_CAPABILITY ].freeze
  PUBLIC_HOSTS_TTL = 45.seconds

  @public_hosts_version = 0
  PUBLIC_HOSTS_LOCK = Mutex.new

  class << self
    def base_domain(env: ENV)
      raw = env["TENANT_SITES_BASE_DOMAIN"].to_s.strip.downcase.delete_suffix(".")
      return nil if raw.empty?
      return nil unless BASE_DOMAIN_PATTERN.match?(raw)

      raw
    end

    def configured?(env: ENV)
      base_domain(env: env).present?
    end

    def normalize_label(label)
      label.is_a?(String) ? label.strip.downcase : nil
    end

    def valid_label?(label)
      normalized = normalize_label(label)
      return false unless normalized && HOST_LABEL_PATTERN.match?(normalized)

      !TenantSubdomainRegistry::RESERVED_SLUGS.include?(normalized)
    end

    def default_host(label, env: ENV)
      normalized = normalize_label(label)
      return nil unless valid_label?(normalized)

      domain = base_domain(env: env)
      return nil unless domain

      host = "#{normalized}.sites.#{domain}"
      return nil if host.length > MAX_HOSTNAME_LENGTH

      host
    end

    def default_origin(label, env: ENV)
      host = default_host(label, env: env)
      return nil unless host

      "https://#{host}#{LocalDeployment.port_suffix(env)}"
    end

    # nil for anything that isn't text, has a NUL anywhere (strip would drop
    # a trailing one, and PostgreSQL refuses it outright), or keeps another
    # control character after trimming: no hostname has one.
    def normalize_hostname(hostname)
      return nil unless hostname.is_a?(String) && hostname.valid_encoding? && !hostname.include?("\0")

      normalized = hostname.strip.downcase.delete_suffix(".")
      normalized unless normalized.match?(/[[:cntrl:]]/)
    end

    def valid_custom_hostname?(hostname, env: ENV)
      normalized = normalize_hostname(hostname)
      return false if normalized.blank? || normalized.length > MAX_HOSTNAME_LENGTH
      return false unless CUSTOM_HOSTNAME_PATTERN.match?(normalized)
      return false if private_or_reserved_hostname?(normalized, env: env)

      true
    end

    # Resolves an active published default site host or verified custom domain
    # through SECURITY DEFINER tenant_domain_resolve(text). Passes the
    # configured TENANT_SITES_BASE_DOMAIN via transaction-local GUC so SQL never
    # hardcodes a base domain literal.
    def resolve(hostname, env: ENV)
      normalized = normalize_hostname(hostname)
      return nil if normalized.blank? || normalized.length > MAX_HOSTNAME_LENGTH

      domain = base_domain(env: env)
      # Transaction-local set_config(..., true) stays scoped to the enclosing
      # transaction/savepoint so SQL reads the env-configured base domain.
      row = ActiveRecord::Base.transaction(requires_new: true) do
        connection = ActiveRecord::Base.connection
        connection.select_value(
          ActiveRecord::Base.sanitize_sql_array([ "SELECT set_config('app.tenant_sites_base_domain', ?, true)", domain.to_s ])
        )
        ActiveRecord::Base.uncached do
          connection.select_one(
            ActiveRecord::Base.sanitize_sql_array([
              "SELECT organization_id, company_id, tenant_site_id, site_host_label, template_key, " \
              "array_to_json(active_capabilities)::text AS active_capabilities_json " \
              "FROM tenant_domain_resolve(?)",
              normalized
            ])
          )
        end
      end
      return nil unless row

      {
        organization_id: row.fetch("organization_id").to_i,
        company_id: row["company_id"]&.to_i,
        tenant_site_id: row.fetch("tenant_site_id").to_i,
        site_host_label: row.fetch("site_host_label"),
        template_key: row.fetch("template_key"),
        active_capabilities: JSON.parse(row.fetch("active_capabilities_json"))
      }
    end

    # The host of a browser Origin a public site would send: https, no path
    # or credentials, and the deployment's HTTPS port. nil for anything else.
    def origin_host(origin, env: ENV)
      return nil unless origin.is_a?(String) && origin.length <= MAX_HOSTNAME_LENGTH + 16

      uri = URI.parse(origin.strip)
      return nil unless uri.is_a?(URI::HTTPS) && uri.userinfo.nil? && uri.host.present?
      return nil unless [ "", "/" ].include?(uri.path) && uri.query.nil? && uri.fragment.nil?
      return nil unless uri.port == LocalDeployment.https_port(env)

      normalize_hostname(uri.host)
    rescue URI::InvalidURIError, URI::InvalidComponentError
      nil
    end

    # Resolves a browser Origin (origin_host's strict form) to its active
    # site, live through tenant_domain_resolve, or nil. Public tax intake
    # (#987) resolves every request this way.
    def resolve_origin(origin, env: ENV)
      host = origin_host(origin, env: env)
      host && resolve(host, env: env)
    end

    # True when the Origin belongs to a published site or verified custom
    # domain that takes public form posts. Answers from a short-lived snapshot
    # of every such host, so CORS preflights and throttled 429s never run a
    # query per visitor-supplied hostname. The form endpoint itself still
    # resolves each post live.
    def public_form_origin?(origin, env: ENV)
      public_origin_capability?(origin, PUBLIC_FORMS_CAPABILITY, env: env)
    end

    # The same for an organization site offering Public Personal Tax Intake
    # (#987), for non-credentialed CORS on the intake routes; the intake
    # endpoint still resolves each request live.
    def public_tax_intake_origin?(origin, env: ENV)
      public_origin_capability?(origin, TAX_INTAKE_CAPABILITY, env: env)
    end

    # host => the public capabilities tenant_domain_resolve grants it, for
    # every published site host and verified custom domain of a tenant whose
    # Website publishing switch is on. Built from active sites only, never
    # keyed by a visitor's hostname, and dropped when a site, domain or
    # publishing or intake switch changes.
    def public_hosts(env: ENV)
      version = PUBLIC_HOSTS_LOCK.synchronize { @public_hosts_version.to_s }
      key = [ "website-public-hosts", base_domain(env: env).to_s ]
      RequestPathCache.store.fetch(key, version: version, expires_in: PUBLIC_HOSTS_TTL) do
        load_public_hosts(env: env)
      end
    end

    def invalidate_public_hosts!
      PUBLIC_HOSTS_LOCK.synchronize { @public_hosts_version += 1 }
    end

    private

    def public_origin_capability?(origin, capability, env:)
      host = origin_host(origin, env: env)
      host.present? && public_hosts(env: env).fetch(host, []).include?(capability)
    end

    # Published hosts of every tenant whose Website publishing switch is on,
    # each confirmed through tenant_domain_resolve.
    def load_public_hosts(env:)
      org_ids, company_scopes = TenantScope.as_system(reason: "List tenants with Website publishing on") do
        [
          OrganizationModuleSwitch.for_key(OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY).open.distinct.pluck(:organization_id),
          CompanyModuleSwitch.open.where(key: ModuleSwitch::WEBSITE_PUBLISHING_KEY).joins(:company).distinct
            .pluck("companies.organization_id", "companies.id")
        ]
      end
      candidates = org_ids.flat_map do |organization_id|
        TenantScope.with_website_org(organization_id) { published_hosts(TenantSite.org_scoped.for_organization(organization_id), env: env) }
      end
      candidates += company_scopes.flat_map do |organization_id, company_id|
        TenantScope.with_website_company(organization_id, company_id) { published_hosts(TenantSite.for_company(company_id), env: env) }
      end
      candidates.uniq.each_with_object({}) do |host, hosts|
        capabilities = Array(resolve(host, env: env)&.fetch(:active_capabilities)) & PUBLIC_HOSTS_CAPABILITIES
        hosts[host] = capabilities.freeze if capabilities.any?
      end.freeze
    end

    def published_hosts(sites, env:)
      sites.where(status: "published").includes(:domains).flat_map do |site|
        [ default_host(site.site_host_label, env: env), *site.domains.select { |domain| domain.dns_status == "verified" && domain.ssl_status == "active" }.map(&:hostname) ]
      end.compact
    end

    def private_or_reserved_hostname?(normalized, env:)
      return true if PRIVATE_HOST_SUFFIXES.any? { |suffix| normalized == suffix || normalized.end_with?(".#{suffix}") }

      reserved_roots = [
        base_domain(env: env),
        TaxPortalOriginRegistry.base_domain(env: env),
        TenantSubdomainRegistry.root_domain
      ].compact.uniq
      reserved_roots.any? { |root| normalized == root || normalized.end_with?(".#{root}") }
    end
  end
end
