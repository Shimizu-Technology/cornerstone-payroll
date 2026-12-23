# frozen_string_literal: true

module ProcessRole
  ALL = "all"
  PAYROLL_WEB = "payroll_web"
  EMPLOYEE_WEB = "employee_web"
  ROLES = [ ALL, PAYROLL_WEB, EMPLOYEE_WEB ].freeze

  # Every route the employee service may mount. Anything else (admin, client,
  # finance, integrations, /cable) means payroll code leaked onto the service.
  EMPLOYEE_WEB_ROUTE_PATTERN = %r{
    \A(?:
      /(?:up|health/dependencies)(?:\(\.:format\))?
      | /api/v1/(?:employee|kiosk|auth)/.+
      | /api/v1/public/tenant_branding
      | /api/v1/public/employee_terms(?:/:kind/:version_number)?
      | /api/v1/public/statement_links/(?:lookup|download)
      | /api/v1/public/tenant_branding/logo/:slug/:file
      | /api/v1/public/tenant_branding/icons/:slug/:file
      | /api/v1/public/tenant_branding/manifest(?:/:file)?
    )\z
  }x
  PUBLIC_W9_ROUTES = %w[/api/v1/public/w9_invites/exchange /api/v1/public/w9_invites/send_otp
    /api/v1/public/w9_invites/verify_otp /api/v1/public/w9_invites/not_meant_for_me /api/v1/public/w9_invites/step
    /api/v1/public/w9_invites/preview /api/v1/public/w9_invites/sign].freeze
  PUBLIC_W4_ROUTES = %w[/api/v1/public/w4_invites/exchange /api/v1/public/w4_invites/send_otp
    /api/v1/public/w4_invites/verify_otp /api/v1/public/w4_invites/not_meant_for_me /api/v1/public/w4_invites/draft
    /api/v1/public/w4_invites/save_step /api/v1/public/w4_invites/confirm /api/v1/public/w4_invites/sign].freeze
  ASSISTED_W4_ROUTES = %w[
    /api/v1/assisted_w4/sessions/redeem
    /api/v1/assisted_w4/sessions/ack
    /api/v1/assisted_w4/sessions/abort
    /api/v1/assisted_w4/sessions/step
    /api/v1/assisted_w4/sessions/sign
    /api/v1/assisted_w4/sessions/cancel
  ].freeze

  # Primary-pool ceiling for the employee service (M4-10, Neon budget).
  EMPLOYEE_WEB_DB_POOL_MAX = 3

  def self.current
    role = ENV.fetch("APP_PROCESS_ROLE", ALL)
    raise ArgumentError, "APP_PROCESS_ROLE must be one of: #{ROLES.join(', ')}" unless ROLES.include?(role)

    role
  end
end
