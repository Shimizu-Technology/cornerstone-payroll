# frozen_string_literal: true

module TaxMigration
  # The _redirects rules a migrated firm's static site carries so every old
  # cornerstone-tax URL still lands somewhere useful (p4.06, #998). They are
  # platform rules (WebsiteRedirectManifest.normalize_platform_rules), never
  # tenant edits, and the public pages (/, /about, /services, /form-2848,
  # /contact) are never redirected: they stay static files.
  #
  # A legacy URL that carries a legacy ID (/admin/clients/:legacy_id,
  # /admin/returns/:legacy_id, /portal/returns/:legacy_id) or a sign-in
  # return path (/staff/sign-in, /staff/sign-in/*) goes to
  # GET /api/v1/public/legacy_tax_redirect, which translates it through the
  # crosswalk. Those rules come before the static rules and the /admin/*,
  # /staff/* and /portal/* catch-alls, since the host applies the first rule
  # that matches. Every other legacy route goes straight to its Payroll page.
  #
  # Rules to the Tax Client Portal are added only when the firm has a branded
  # portal URL.
  module LegacyRedirectManifest
    STATUS = 302
    REDIRECTOR_PATH = "/api/v1/public/legacy_tax_redirect"

    # Legacy staff page => Payroll staff app page. The legacy time and
    # schedule boards have no Tax Practice page; they open Tax home.
    STAFF_PATHS = {
      "/admin/clients" => "/tax/clients",
      "/admin/returns" => "/tax/returns",
      "/admin/operations" => "/tax/operations",
      "/admin/tasks" => "/tax/daily-tasks",
      "/admin/activity" => "/tax/audit-logs",
      "/admin/settings" => "/tax/settings",
      "/admin/users" => "/tax/settings",
      "/admin/time" => "/tax",
      "/admin/schedule" => "/tax",
      "/admin" => "/tax",
      "/staff" => "/tax"
    }.freeze
    STAFF_HOME = "/tax"

    # Legacy portal page => Tax Client Portal page. Documents live on each
    # return in the new portal.
    PORTAL_PATHS = {
      "/portal/returns" => "/returns",
      "/portal/documents" => "/returns",
      "/portal/settings" => "/settings",
      "/portal" => "/returns"
    }.freeze

    # Personal tax intake isn't part of the static bundle (the Business Tax
    # Inquiry at /intake/business is), so the legacy intake links open
    # Contact.
    INTAKE_PATHS = { "/intake" => "/contact/", "/intake/personal" => "/contact/" }.freeze

    # The legacy sign-in page's return path parameters, in the order it read them.
    SIGN_IN_PARAMS = %w[return_to redirect_url].freeze

    # [legacy path, redirector kind, needs the portal]
    DYNAMIC_RULES = [
      [ "/admin/clients/:legacy_id", "admin_client", false ],
      [ "/admin/returns/:legacy_id", "admin_return", false ],
      [ "/portal/returns/:legacy_id", "portal_return", true ],
      [ "/staff/sign-in", "staff_sign_in", false ],
      [ "/staff/sign-in/*", "staff_sign_in", false ]
    ].freeze

    module_function

    # site_host: the site's own host, which the redirector resolves to the
    # firm. api_origin, staff_origin and portal_url are https:// origins.
    def rules(site_host:, api_origin:, staff_origin:, portal_url: nil)
      unless site_host.is_a?(String) && WebsiteHostRegistry::BASE_DOMAIN_PATTERN.match?(site_host)
        raise ArgumentError, "The site host isn't a hostname"
      end
      raise ArgumentError, "The public API origin isn't an https:// origin" unless https_origin?(api_origin)
      raise ArgumentError, "The staff app origin isn't an https:// origin" unless https_origin?(staff_origin)
      raise ArgumentError, "The portal URL isn't an https:// origin" unless portal_url.nil? || https_origin?(portal_url)

      dynamic = DYNAMIC_RULES.flat_map do |from, kind, portal|
        next [] if portal && portal_url.nil?

        target = "#{api_origin}#{REDIRECTOR_PATH}?kind=#{kind}&host=#{site_host}"
        next [ rule(from, "#{target}&legacy_id=:legacy_id") ] if from.include?(":legacy_id")

        # The host doesn't add the visitor's query to a target that has its
        # own, so each return path parameter gets its own rule, ahead of the
        # bare rule that opens Tax home.
        SIGN_IN_PARAMS.map { |name| rule(from, "#{target}&#{name}=:#{name}", query: { name => ":#{name}" }) } +
          [ rule(from, target) ]
      end
      static = STAFF_PATHS.map { |from, to| rule(from, "#{staff_origin}#{to}") } +
        INTAKE_PATHS.map { |from, to| rule(from, to) }
      static += PORTAL_PATHS.map { |from, to| rule(from, "#{portal_url}#{to}") } if portal_url
      splats = [ rule("/admin/*", "#{staff_origin}#{STAFF_HOME}"), rule("/staff/*", "#{staff_origin}#{STAFF_HOME}") ]
      splats << rule("/portal/*", "#{portal_url}/:splat") if portal_url

      WebsiteRedirectManifest.normalize_platform_rules(dynamic + static + splats)
    end

    def rule(from, to, query: nil)
      { "from" => from, "to" => to, "status" => STATUS, "query" => query }.compact
    end

    def https_origin?(value)
      value.is_a?(String) && WebsitePublisher.https_origin(value) == value
    end
  end
end
