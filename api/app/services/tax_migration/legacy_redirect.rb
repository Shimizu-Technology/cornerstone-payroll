# frozen_string_literal: true

module TaxMigration
  # Where one legacy cornerstone-tax URL goes now (p4.06, #998), for
  # GET /api/v1/public/legacy_tax_redirect. The static site's _redirects
  # (LegacyRedirectManifest) sends the legacy URLs that carry an ID here with
  # kind, host (the site's own host) and legacy_id.
  #
  # The firm and any crosswalk entry come only from legacy_tax_redirect_lookup,
  # which answers only for a live site's host and returns routing fields,
  # never taxpayer data.
  #
  # A destination is always built here from a fixed path on one of two
  # origins, never from a request value:
  # - the Payroll staff app (FRONTEND_URL, an https:// origin) for /admin and
  #   /staff routes;
  # - the firm's branded Tax Client Portal origin for /portal routes, only
  #   while that portal is live.
  # An unknown, non-numeric or other-firm legacy ID gets the same list page
  # as any miss, so the answer never says whether an ID exists.
  class LegacyRedirect
    # The staff app origin isn't configured; nothing is redirected.
    class NotConfigured < StandardError; end

    PATH = %r{\A/api/v1/public/legacy_tax_redirect/?\z}
    KINDS = %w[admin_client admin_return portal_return staff_sign_in].freeze
    LEGACY_ID = /\A[1-9][0-9]{0,17}\z/
    RETURN_TO_MAX = 500
    # A relative path only: no scheme, host, backslash, whitespace or control
    # character.
    RETURN_TO = %r{\A/(?![/\\])[^\\\s[:cntrl:]]*\z}
    LEGACY_RECORD_PATH = %r{\A/admin/(clients|returns)/([^/]+)\z}
    RECORDS = {
      "clients" => [ "tax_client", "/tax/clients" ],
      "returns" => [ "tax_return", "/tax/returns" ]
    }.freeze
    PORTAL_RETURNS = "/returns"
    DESTINATION_PATH = %r{\A/[a-z0-9/-]*\z}

    def self.staff_origin(env: ENV)
      WebsitePublisher.https_origin(env["FRONTEND_URL"])
    end

    # params: the request's query parameters (string keys).
    def initialize(params, env: ENV)
      @params = params.to_h.stringify_keys
      @env = env
    end

    # The https:// URL to send the visitor to, or nil when the kind needs the
    # firm's portal and the host has no live one. Raises NotConfigured when
    # the staff app origin isn't set.
    def location
      staff = self.class.staff_origin(env: @env)
      raise NotConfigured, "FRONTEND_URL must be an https:// origin" unless staff

      case text("kind")
      when "admin_client" then staff_url(staff, record_path("clients", legacy_id(text("legacy_id"))))
      when "admin_return" then staff_url(staff, record_path("returns", legacy_id(text("legacy_id"))))
      when "portal_return" then portal_location
      else staff_url(staff, sign_in_path)
      end
    end

    private

    def portal_location
      id = legacy_id(text("legacy_id"))
      row = lookup("tax_return", id)
      origin = row && TaxPortalOriginRegistry.portal_origin(row["portal_host_label"], env: @env)
      return nil unless origin&.start_with?("https://")

      native = row["native_id"]
      checked("#{origin}#{PORTAL_RETURNS}#{"/#{Integer(native)}" if native}", origin)
    end

    # The Payroll page a legacy sign-in return path stood for, or Tax home.
    def sign_in_path
      raw = text("return_to") || text("redirect_url")
      return LegacyRedirectManifest::STAFF_HOME unless raw && raw.length <= RETURN_TO_MAX && RETURN_TO.match?(raw)

      path = raw.split(/[?#]/, 2).first
      path = path.chomp("/") unless path == "/"
      if (match = LEGACY_RECORD_PATH.match(path))
        return record_path(match[1], legacy_id(match[2]))
      end

      LegacyRedirectManifest::STAFF_PATHS.fetch(path, LegacyRedirectManifest::STAFF_HOME)
    end

    def record_path(collection, id)
      entity_type, list = RECORDS.fetch(collection)
      native = id && lookup(entity_type, id)&.fetch("native_id")
      native ? "#{list}/#{Integer(native)}" : list
    end

    def staff_url(origin, path)
      checked("#{origin}#{path}", origin)
    end

    # Belt and braces: the URL is the allowed origin plus a plain path.
    def checked(url, origin)
      path = url.delete_prefix(origin)
      raise ArgumentError, "Legacy redirect left its allowed origin" unless url.start_with?("#{origin}/") && DESTINATION_PATH.match?(path)

      url
    end

    def legacy_id(value)
      value.to_i if value && LEGACY_ID.match?(value)
    end

    def text(key)
      value = @params[key]
      value if value.is_a?(String) && !value.empty?
    end

    # One row from legacy_tax_redirect_lookup for the request's host, or nil.
    # Like WebsiteHostRegistry.resolve, the base domain reaches SQL only as a
    # transaction-local setting.
    def lookup(entity_type, legacy_id)
      host = WebsiteHostRegistry.normalize_hostname(text("host"))
      return nil if host.blank? || host.length > WebsiteHostRegistry::MAX_HOSTNAME_LENGTH

      ActiveRecord::Base.transaction(requires_new: true) do
        connection = ActiveRecord::Base.connection
        connection.select_value(ActiveRecord::Base.sanitize_sql_array([
          "SELECT set_config('app.tenant_sites_base_domain', ?, true)", WebsiteHostRegistry.base_domain(env: @env).to_s
        ]))
        ActiveRecord::Base.uncached do
          connection.select_one(ActiveRecord::Base.sanitize_sql_array([
            "SELECT organization_id, portal_host_label, native_id FROM legacy_tax_redirect_lookup(?, ?, ?)",
            host, entity_type, legacy_id
          ]))
        end
      end
    end
  end
end
