# frozen_string_literal: true

module EmployeeEmails
  # The employer's look in an employee email: the name and app title the
  # employee app shows, the uploaded logo served by our own API, and a button
  # color that always carries white text at 4.5:1 (the same rule as
  # actionColorFor in web/src/employee/brand.ts).
  #
  # Only public branding is read, plus the first Help contact email as the
  # reply-to address. Help contacts are otherwise shown only to signed-in
  # employees; the recipient here is that employee. A demo company's
  # reply-to is only ever an allow-listed address.
  Brand = Data.define(:name, :app_name, :logo_url, :primary_color, :help_email)

  class Brand
    # Payroll blue, the employee app's color when a client sets none.
    FALLBACK_COLOR = "#194baa"
    # Slate-800, for buttons when the client's color is too light for white text.
    NEUTRAL_ACTION_COLOR = "#1e293b"
    MIN_TEXT_CONTRAST = 4.5
    LIGHT_LUMINANCE = 0.4
    # Public API origin that serves uploaded logos and generated PNG icons.
    # Checks explicit PUBLIC_API_URL first, then existing production Render
    # settings (EMPLOYEE_API_URL on Payroll web & worker, RENDER_EXTERNAL_URL
    # injected automatically by Render on web services). Without any valid
    # origin, emails fall back cleanly to the initial/Cornerstone badge.
    ASSET_ORIGIN_ENV = "PUBLIC_API_URL"
    ASSET_ORIGIN_ENVS = %w[PUBLIC_API_URL EMPLOYEE_API_URL RENDER_EXTERNAL_URL].freeze
    HOSTED_API_HOSTS = %w[
      cornerstone-payroll.onrender.com
      cornerstone-payroll-employee-api.onrender.com
      cornerstone-payroll-usw.onrender.com
      cornerstone-payroll-usw-employee-api.onrender.com
    ].freeze
    NON_PRODUCTION_HOSTS = %w[localhost 127.0.0.1 [::1] www.example.com example.org].freeze

    def self.for(company)
      branding = company.branding.is_a?(Hash) ? company.branding.stringify_keys : {}
      new(
        name: TenantSubdomainRegistry.display_text(branding["display_name"], TenantSubdomainRegistry::DISPLAY_NAME_MAX) || company.name.to_s.squish,
        app_name: TenantSubdomainRegistry.display_text(branding["app_name"], TenantSubdomainRegistry::APP_NAME_MAX),
        logo_url: logo_url_for(company),
        primary_color: TenantSubdomainRegistry.hex_color(branding["primary_color"]),
        help_email: help_email_for(company)
      )
    end

    # Only our own logo route, never a client-entered logo URL: an outside
    # host would see every time an employee opens the email. The route serves
    # an uploaded logo only while the company's subdomain is live.
    def self.logo_url_for(company)
      origin = asset_origin
      return unless origin && company.brand_logo_digest && company.brand_logo_extension.present?
      return unless EmployeeLinks::AppUrl.subdomain_live?(company)

      TenantSubdomainRegistry.uploaded_logo_url(company, company.subdomain_slug, origin)
    end

    # Resolves the public HTTPS API origin from the first non-blank setting in
    # ASSET_ORIGIN_ENVS. An explicitly set but invalid higher-priority value
    # fails closed (returns nil) instead of silently masking misconfiguration.
    def self.asset_origin(env = ENV)
      ASSET_ORIGIN_ENVS.each do |name|
        raw = env[name].to_s.strip
        next if raw.empty?

        return parse_asset_origin(raw, env: env)
      end
      nil
    end

    # A bare public https origin: no path, credentials, query or non-443 port
    # (except under DEPLOYMENT_ENV=local, where LocalDeployment allows the
    # configured local HTTPS port).
    def self.parse_asset_origin(raw, env: ENV)
      trimmed = raw.to_s.strip.delete_suffix("/")
      return if trimmed.empty?

      if LocalDeployment.local?(env)
        return trimmed.downcase if LocalDeployment.local_origin?(trimmed, env)
        return nil
      end

      uri = URI.parse(trimmed)
      return unless uri.is_a?(URI::HTTPS) && uri.path.empty? && uri.port == 443 && trimmed.match?(%r{\Ahttps://[^:/]+\z}i)
      return unless TenantSubdomainRegistry.https_url(trimmed)

      "https://#{uri.host.downcase}"
    rescue URI::InvalidURIError
      nil
    end

    # Origin used by public branding and manifest HTTP endpoints to build
    # absolute logo/icon URLs. Prefers the configured origin; otherwise only
    # accepts an explicitly allowlisted API host from HTTP_HOST (never raw
    # untrusted Host or X-Forwarded-Host headers).
    def self.public_asset_origin_for(request, env: ENV)
      configured = asset_origin(env)
      return configured if configured.present?

      raw_host = request.get_header("HTTP_HOST").to_s.strip.downcase
      return if raw_host.empty? || raw_host.match?(/[\/\s@?#]/)

      scheme = request.protocol.to_s.delete_suffix("://").downcase
      uri = URI.parse("#{scheme}://#{raw_host}")
      return unless %w[http https].include?(uri.scheme) && uri.host.present? && uri.userinfo.nil? && uri.path.empty?

      host = uri.host.downcase
      return unless allowlisted_request_host?(host, port: uri.port, scheme: uri.scheme, env: env)

      default_port = (uri.scheme == "https" ? 443 : 80)
      port_part = uri.port && uri.port != default_port ? ":#{uri.port}" : ""
      "#{uri.scheme}://#{host}#{port_part}"
    rescue URI::InvalidURIError
      nil
    end

    def self.allowlisted_request_host?(host, port:, scheme:, env: ENV)
      root = TenantSubdomainRegistry.root_domain
      canonical_api_hosts = [ "api.#{root}", "employee-api.#{root}" ]

      if LocalDeployment.local?(env)
        return scheme == "https" && port == LocalDeployment.https_port(env) && canonical_api_hosts.include?(host)
      end

      if Rails.env.production?
        return scheme == "https" && port == 443 && (canonical_api_hosts + HOSTED_API_HOSTS).include?(host)
      end

      (canonical_api_hosts + HOSTED_API_HOSTS + NON_PRODUCTION_HOSTS).include?(host)
    end
    private_class_method :allowlisted_request_host?

    def self.help_email_for(company)
      company.help_contacts.to_a.each do |contact|
        email = contact.email.to_s.delete("\u2028\u2029").strip
        next unless reply_to_address?(email)
        return email unless company.demo?
        return email if DemoOutbound.listed?(company, email)
      end
      nil
    end

    def self.reply_to_address?(email)
      EmployeeLinks.email_format?(email) && Mail::Address.new(email).address == email
    rescue Mail::Field::ParseError
      false
    end

    # A six-digit hex color, or Payroll blue. Anything else could break out
    # of a style attribute.
    def self.safe_color(value)
      TenantSubdomainRegistry.hex_color(value)&.downcase || FALLBACK_COLOR
    end

    def self.contrast_with_white(hex)
      1.05 / (relative_luminance(hex) + 0.05)
    end

    def self.relative_luminance(hex)
      red, green, blue = hex.delete_prefix("#").scan(/../).map { |pair| pair.to_i(16) / 255.0 }
      channel = ->(value) { value <= 0.03928 ? value / 12.92 : ((value + 0.055) / 1.055)**2.4 }
      (0.2126 * channel.call(red)) + (0.7152 * channel.call(green)) + (0.0722 * channel.call(blue))
    end

    # The color as entered, a darker shade of it, or neutral for light colors.
    def self.action_color_for(hex)
      hex = safe_color(hex)
      return hex if contrast_with_white(hex) >= MIN_TEXT_CONTRAST
      return NEUTRAL_ACTION_COLOR if relative_luminance(hex) > LIGHT_LUMINANCE

      rgb = hex.delete_prefix("#").scan(/../).map { |pair| pair.to_i(16).to_f }
      60.times do
        break if contrast_with_white(to_hex(rgb)) >= MIN_TEXT_CONTRAST

        rgb = rgb.map { |value| value * 0.93 }
      end
      to_hex(rgb)
    end

    def self.to_hex(rgb)
      "##{rgb.map { |value| value.round.clamp(0, 255).to_s(16).rjust(2, '0') }.join}"
    end

    # Mirrors tintOf(hex, amount = 0.9) in web/src/employee/brand.ts so the
    # server-rendered Web App Manifest uses the exact same background tint.
    def self.tint_of(hex, amount = 0.9)
      rgb = safe_color(hex).delete_prefix("#").scan(/../).map { |pair| pair.to_i(16) }
      to_hex(rgb.map { |value| value + ((255 - value) * amount) })
    end

    # The client's own color, for the top stripe (no text sits on it).
    def decoration_color
      self.class.safe_color(primary_color)
    end

    def action_color
      self.class.action_color_for(decoration_color)
    end

    def monogram
      name.to_s[/[[:alnum:]]/]&.upcase || "C"
    end

    # "MoSa's Team" when the client named the app, otherwise "the Harbor
    # Finch Kitchen employee app".
    def app_title
      app_name || "the #{name} employee app"
    end

    # The small line under the name in the header.
    def header_subtitle
      app_name || "Employee app"
    end
  end
end
