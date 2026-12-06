# frozen_string_literal: true

require "uri"

module TaxStaffAccess
  # Resolves the Cornerstone Tax staff entrance URL for Tax-only invitations
  # and post-MFA sign-in handoff without ever pointing to a Payroll client
  # subdomain or an invalid URL.
  module EntranceUrl
    module_function

    def resolve(env: ENV)
      explicit = sanitize_url(env["TAX_STAFF_ENTRANCE_URL"])
      return explicit if explicit

      env["TAX_STAFF_ALLOWED_ORIGINS"].to_s.split(",").each do |raw|
        normalized = ClerkTokenVerifier.normalize_origin(raw)
        next if normalized.nil? || TenantSubdomainRegistry.client_origin?(normalized)

        return normalized
      end

      nil
    end

    def sanitize_url(raw)
      return nil unless raw.is_a?(String)

      candidate = raw.strip
      return nil if candidate.empty?

      uri = URI.parse(candidate)
      return nil unless %w[http https].include?(uri.scheme) && uri.host.present?
      return nil if TenantSubdomainRegistry.client_origin?(candidate)

      candidate
    rescue URI::InvalidURIError
      nil
    end
  end
end
