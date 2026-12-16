# frozen_string_literal: true

require "uri"

module TaxStaffAccess
  # Resolves the Cornerstone Tax staff entrance URL for Tax-only invitations
  # and post-MFA sign-in handoff without ever pointing to a Payroll client
  # subdomain, an insecure non-local URL, or an origin outside
  # TAX_STAFF_ALLOWED_ORIGINS.
  #
  # The legacy entrance belongs to the shared-login era: resolve_for answers
  # it for an organization only while org.tax_staff_shared_login is still on
  # and Payroll's native Tax records are not yet the master (p4.08). After
  # that the organization's Tax staff work in Payroll's own /tax workspace.
  module EntranceUrl
    STAFF_SIGN_IN_PATH = "/staff/sign-in"
    NATIVE_WORKSPACE_PATH = "/tax"
    RUNTIME_STATE_SQL = "SELECT ? = ANY (active_switch_keys) FROM organization_module_runtime_state(?)"
    LOCAL_DEV_HOSTS = %w[localhost 127.0.0.1].freeze
    VALID_HOST_LABEL = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
    MAX_HOST_LENGTH = 253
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

    # The legacy entrance for this organization's Tax staff, or nil once the
    # organization has retired shared login or moved to native Tax.
    def resolve_for(organization, env: ENV)
      return nil unless legacy_entrance_open?(organization)

      resolve(env: env)
    end

    def legacy_entrance_open?(organization)
      organization.is_a?(Organization) && organization.tax_staff_shared_login_enabled? &&
        !TaxPracticeNativeMaster.enabled?(organization)
    end

    # Whether the organization's Tax staff now work in Payroll's own Tax
    # workspace: the native master is on, or org.tax_practice.workspace is.
    # Read through organization_module_runtime_state like Tax Practice's own
    # gate, so the answer holds in any scope.
    def native_workspace_on?(organization)
      return false unless organization.is_a?(Organization) && organization.id.present?
      return true if TaxPracticeNativeMaster.enabled?(organization)

      sql = ActiveRecord::Base.sanitize_sql_array([
        RUNTIME_STATE_SQL, OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, organization.id
      ])
      ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
    end

    # Payroll's native Tax workspace on the staff console origin, or nil when
    # FRONTEND_URL isn't a valid origin: a well-formed host and port, no
    # userinfo, and HTTPS outside development and test.
    def native_workspace_url
      origin = WorkspaceDestinations.staff_origin
      return nil unless origin && native_origin_allowed?(URI.parse(origin))

      "#{origin}#{NATIVE_WORKSPACE_PATH}"
    rescue URI::InvalidURIError
      nil
    end

    def native_origin_allowed?(uri)
      return false unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.blank?
      return false unless VALID_PORT_RANGE.cover?(uri.port)

      host = uri.host.downcase
      return false if host.length > MAX_HOST_LENGTH || host.include?("%") || host.start_with?(".") || host.end_with?(".")
      return false if host.split(".", -1).any? { |label| !label.match?(VALID_HOST_LABEL) }

      uri.scheme.downcase == "https" || Rails.env.local?
    end
    private_class_method :native_origin_allowed?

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
      return false if host.length > MAX_HOST_LENGTH || host.include?("%") || host.start_with?(".") || host.end_with?(".")
      return false if host.split(".", -1).any? { |label| !label.match?(VALID_HOST_LABEL) }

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
