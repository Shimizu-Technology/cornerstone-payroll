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

    def normalize_hostname(hostname)
      return nil unless hostname.is_a?(String)

      hostname.strip.downcase.delete_suffix(".")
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

    # True when the Origin belongs to a published site or verified custom
    # domain that can take public form posts right now.
    def public_form_origin?(origin, env: ENV)
      host = origin_host(origin, env: env)
      host.present? && resolve(host, env: env)&.fetch(:active_capabilities)&.include?("public_forms") == true
    end

    private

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
