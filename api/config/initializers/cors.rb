# frozen_string_literal: true

module PayrollCors
  DEFAULT_ORIGINS = %w[
    http://localhost:5173 http://127.0.0.1:5173
    http://localhost:4173 http://127.0.0.1:4173
    http://localhost:4174 http://127.0.0.1:4174
  ].freeze
  STATIC_ORIGINS = ENV.fetch("CORS_ORIGINS", "").split(",").map(&:strip).reject(&:empty?)
    .presence&.reject { |origin| origin.include?("*") }&.freeze || DEFAULT_ORIGINS
  METHODS = [ :get, :post, :put, :patch, :delete, :options, :head ].freeze
  EXPOSED_HEADERS = %w[
    Content-Disposition Retry-After X-Idempotent-Replay X-Pay-Stubs-Generated X-Pay-Stubs-Skipped X-Content-SHA256 X-Export-Reference X-File-Record
  ].freeze

  def self.static_origin?(origin)
    return false if ProcessRole.current == ProcessRole::EMPLOYEE_WEB

    STATIC_ORIGINS.include?(origin) &&
      !TenantSubdomainRegistry.client_origin?(origin) &&
      !TaxPortalOriginRegistry.portal_origin?(origin)
  end

  def self.tenant_origin_allowed?(origin, env)
    return false unless TenantSubdomainRegistry.origin_pattern.match?(origin)

    path = TenantSubdomainRegistry.cors_path(env.fetch("PATH_INFO"))
    public_methods = case path
    when TenantSubdomainRegistry::BRANDING_PATH then TenantSubdomainRegistry::BRANDING_METHODS
    when TenantSubdomainRegistry::MANIFEST_PATH then TenantSubdomainRegistry::MANIFEST_METHODS
    when TenantSubdomainRegistry::TERMS_PATH then TenantSubdomainRegistry::TERMS_METHODS
    when TenantSubdomainRegistry::STATEMENT_LINK_PATH then TenantSubdomainRegistry::STATEMENT_LINK_METHODS
    end
    if public_methods
      method = env["HTTP_ACCESS_CONTROL_REQUEST_METHOD"] if env["REQUEST_METHOD"] == "OPTIONS"
      return false unless public_methods.include?(method || env["REQUEST_METHOD"])
    elsif !TenantSubdomainRegistry::PORTAL_PATH.match?(path)
      return false
    end

    # Rack::Cors runs before the Rails executor, including for preflights.
    Rails.application.executor.wrap { TenantSubdomainRegistry.allowed_origin?(origin) }
  end

  # A published Website or verified custom domain posting a public form
  # (#988). Never with credentials, and only on the form endpoint.
  def self.website_form_origin_allowed?(origin, env)
    return false unless WebsiteHostRegistry::PUBLIC_FORMS_PATH.match?(TenantSubdomainRegistry.cors_path(env.fetch("PATH_INFO")).to_s)

    method = env["HTTP_ACCESS_CONTROL_REQUEST_METHOD"] if env["REQUEST_METHOD"] == "OPTIONS"
    return false unless WebsiteHostRegistry::PUBLIC_FORMS_METHODS.include?(method || env["REQUEST_METHOD"])
    return false if WebsiteHostRegistry.origin_host(origin).nil?

    Rails.application.executor.wrap { WebsiteHostRegistry.public_form_origin?(origin) }
  rescue ActiveRecord::ActiveRecordError, TenantScope::ConflictingContextError => error
    PayrollTelemetry.log(:error, "website_form_cors_lookup_failed", error_class: error.class.name)
    false
  end

  def self.tax_portal_origin_allowed?(origin, env)
    pattern = TaxPortalOriginRegistry.origin_pattern
    return false unless pattern&.match?(origin)

    path = TenantSubdomainRegistry.cors_path(env.fetch("PATH_INFO"))
    return false if path.nil?

    restricted_methods = case path
    when TaxPortalOriginRegistry::AUTH_ME_PATH then TaxPortalOriginRegistry::AUTH_ME_METHODS
    when TaxPortalOriginRegistry::BRANDING_PATH then TaxPortalOriginRegistry::BRANDING_METHODS
    end
    if restricted_methods
      method = env["HTTP_ACCESS_CONTROL_REQUEST_METHOD"] if env["REQUEST_METHOD"] == "OPTIONS"
      return false unless restricted_methods.include?(method || env["REQUEST_METHOD"])
    elsif !TaxPortalOriginRegistry::PORTAL_PATH.match?(path)
      return false
    end

    Rails.application.executor.wrap { TaxPortalOriginRegistry.allowed_origin?(origin) }
  end

  # A verified custom domain or active published site host whose
  # organization offers Public Personal Tax Intake (#987), only on the intake
  # routes and only for POST: never credentialed, never a static, client or
  # portal origin. Answered from WebsiteHostRegistry's shared public-host
  # snapshot; a lookup failure answers false.
  def self.public_tax_intake_origin_allowed?(origin, env)
    path = TenantSubdomainRegistry.cors_path(env.fetch("PATH_INFO"))
    return false unless path && WebsiteHostRegistry::TAX_INTAKE_PATH.match?(path)

    method = env["HTTP_ACCESS_CONTROL_REQUEST_METHOD"] if env["REQUEST_METHOD"] == "OPTIONS"
    return false unless WebsiteHostRegistry::TAX_INTAKE_METHODS.include?(method || env["REQUEST_METHOD"])
    return false if WebsiteHostRegistry.origin_host(origin).nil? || STATIC_ORIGINS.include?(origin) ||
      TenantSubdomainRegistry.client_origin?(origin) || TaxPortalOriginRegistry.portal_origin?(origin)

    Rails.application.executor.wrap { WebsiteHostRegistry.public_tax_intake_origin?(origin) }
  rescue ActiveRecord::ActiveRecordError, TenantScope::ConflictingContextError => error
    PayrollTelemetry.log(:error, "tax_intake_cors_lookup_failed", error_class: error.class.name)
    false
  end
end

Rails.application.config.middleware.insert_before 0, Rack::Cors do
  allow do
    origins { |origin, _env| PayrollCors.static_origin?(origin) }

    resource "*", headers: :any, methods: PayrollCors::METHODS,
      expose: PayrollCors::EXPOSED_HEADERS, credentials: true
  end

  allow do
    origins { |origin, env| PayrollCors.tenant_origin_allowed?(origin, env) }

    resource TenantSubdomainRegistry::BRANDING_PATH,
      headers: :any, methods: TenantSubdomainRegistry::BRANDING_METHODS.map(&:downcase), credentials: false, max_age: 0
    resource TenantSubdomainRegistry::MANIFEST_PATH,
      headers: :any, methods: TenantSubdomainRegistry::MANIFEST_METHODS.map(&:downcase), credentials: false, max_age: 0
    resource TenantSubdomainRegistry::TERMS_PATH,
      headers: :any, methods: TenantSubdomainRegistry::TERMS_METHODS.map(&:downcase), credentials: false, max_age: 0
    resource TenantSubdomainRegistry::STATEMENT_LINK_PATH, headers: :any,
      methods: TenantSubdomainRegistry::STATEMENT_LINK_METHODS.map(&:downcase), expose: %w[Content-Disposition],
      credentials: false, max_age: 0
    resource TenantSubdomainRegistry::PORTAL_PATH, headers: :any, methods: PayrollCors::METHODS,
      expose: PayrollCors::EXPOSED_HEADERS, credentials: true, max_age: 0
  end

  allow do
    origins { |origin, env| PayrollCors.website_form_origin_allowed?(origin, env) }

    resource WebsiteHostRegistry::PUBLIC_FORMS_PATH, headers: %w[Content-Type Accept],
      methods: %i[post options], credentials: false, max_age: 600
  end

  allow do
    origins { |origin, env| PayrollCors.tax_portal_origin_allowed?(origin, env) }

    resource TaxPortalOriginRegistry::PORTAL_PATH, headers: :any, methods: PayrollCors::METHODS,
      expose: PayrollCors::EXPOSED_HEADERS, credentials: true, max_age: 0
    resource TaxPortalOriginRegistry::AUTH_ME_PATH, headers: :any,
      methods: TaxPortalOriginRegistry::AUTH_ME_METHODS.map(&:downcase),
      expose: PayrollCors::EXPOSED_HEADERS, credentials: true, max_age: 0
    # Public firm branding needs no cookies or token (#990).
    resource TaxPortalOriginRegistry::BRANDING_PATH, headers: :any,
      methods: TaxPortalOriginRegistry::BRANDING_METHODS.map(&:downcase), credentials: false, max_age: 0
  end

  allow do
    origins { |origin, env| PayrollCors.public_tax_intake_origin_allowed?(origin, env) }

    resource "/api/v1/public/tax_intake/*", headers: %w[Content-Type X-Tax-Intake-Upload-Token X-Tax-Intake-Office-Token],
      methods: WebsiteHostRegistry::TAX_INTAKE_METHODS.map(&:downcase), expose: %w[Retry-After],
      credentials: false, max_age: 0
  end
end
