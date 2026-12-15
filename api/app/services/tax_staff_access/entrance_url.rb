# frozen_string_literal: true

require "uri"

module TaxStaffAccess
  # Resolves the Cornerstone Tax staff entrance URL for Tax-only invitations
  # and post-MFA sign-in handoff without ever pointing to a Payroll client
  # subdomain, an insecure non-local URL, or an origin outside
  # TAX_STAFF_ALLOWED_ORIGINS.
  module EntranceUrl
    STAFF_SIGN_IN_PATH = "/staff/sign-in"
    LOCAL_DEV_HOSTS = %w[localhost 127.0.0.1].freeze
    VALID_HOST_PATTERN = /\A[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?\z/
    VALID_PORT_RANGE = (1..65_535)

    module_function

    def resolve(env: ENV)
      allowed_origins_configured = env["TAX_STAFF_ALLOWED_ORIGINS"].to_s.strip.present?
      allowed_origins = parse_allowed_origins(env["TAX_STAFF_ALLOWED_ORIGINS"])

      raw_explicit = env["TAX_STAFF_ENTRANCE_URL"]
      if raw_explicit.is_a?(String) && raw_explicit.strip.present?
        return sanitize_url(
          raw_explicit,
          allowed_origins: allowed_origins_configured ? allowed_origins : nil
        )
      end

      allowed_origins.each do |origin|
        return "#{origin}#{STAFF_SIGN_IN_PATH}"
      end

      nil
    end

    def sanitize_url(raw, allowed_origins: nil)
      return nil unless raw.is_a?(String)

      candidate = raw.strip
      return nil if candidate.empty?

      uri = URI.parse(candidate)
      return nil unless allowed_uri?(uri)
      return nil if TenantSubdomainRegistry.client_origin?(candidate) || TaxPortalOriginRegistry.portal_origin?(candidate)

      if !allowed_origins.nil?
        origin = origin_for_uri(uri)
        return nil unless allowed_origins.include?(origin)
      end

      candidate
    rescue URI::InvalidURIError
      nil
    end

    def parse_allowed_origins(raw_origins)
      raw_origins.to_s.split(",").filter_map do |raw|
        normalized = ClerkTokenVerifier.normalize_origin(raw)
        next if normalized.nil?

        uri = URI.parse(normalized)
        next unless allowed_uri?(uri)
        next if TenantSubdomainRegistry.client_origin?(normalized) || TaxPortalOriginRegistry.portal_origin?(normalized)

        normalized
      rescue URI::InvalidURIError
        nil
      end
    end
    private_class_method :parse_allowed_origins

    def allowed_uri?(uri)
      return false unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.blank?
      return false unless VALID_PORT_RANGE.cover?(uri.port)

      host = uri.host.downcase
      return false if host.include?("%") || !host.match?(VALID_HOST_PATTERN)

      scheme = uri.scheme.downcase
      return true if scheme == "https"

      scheme == "http" && Rails.env.development? && LOCAL_DEV_HOSTS.include?(host)
    end
    private_class_method :allowed_uri?

    def origin_for_uri(uri)
      scheme = uri.scheme.downcase
      host = uri.host.downcase
      default_port = (scheme == "https" ? 443 : 80)
      port_suffix = uri.port && uri.port != default_port ? ":#{uri.port}" : ""
      "#{scheme}://#{host}#{port_suffix}"
    end
    private_class_method :origin_for_uri
  end
end
