# frozen_string_literal: true

class Rack::Attack
  Rack::Attack.cache.store = RackAttackStore.build(ENV["RACK_ATTACK_REDIS_URL"])
  Rack::Attack.enabled = !Rails.env.test?

  def self.throttle_ip(request)
    proxy_ip = AssistedW4ProxyIp.verified_ip(request)
    return proxy_ip if proxy_ip

    remote_addr = request.get_header("REMOTE_ADDR").to_s
    trusted_proxies = Rails.application.config.action_dispatch.trusted_proxies.presence ||
                      ActionDispatch::RemoteIp::TRUSTED_PROXIES

    return remote_addr unless trusted_proxies.any? { |proxy| proxy === remote_addr }

    request.ip
  end

  def self.throttle_path(request)
    request.env.fetch("payroll.throttle_path") do
      request.env["payroll.throttle_path"] = TenantSubdomainRegistry.cors_path(request.path).to_s
    end
  end

  AUTH_PATH = %r{\A/api/(?:v1/)?(?:auth|sessions|invitations)(?:/|\.[^/]+\z|\z)}
  # The one auth route a client subdomain calls (the employee app's /auth/me).
  TENANT_AUTH_PATH = %r{\A/api/v1/auth/me/?\z}
  EMPLOYEE_PATH = %r{\A/api/v1/employee(?:/|\.[^/]+\z|\z)}
  INTERNAL_PATH = %r{\A/api/v1/internal(?:/|\z)}
  INTERNAL_TAX_STAFF_VERIFY_PATH = %r{\A/api/v1/internal/tax_staff_access/verify/?\z}
  CLERK_SESSION_PATTERN = /\Asess_[A-Za-z0-9]{1,64}\z/
  BEARER_TOKEN = /\ABearer ([A-Za-z0-9_-]{1,2048}\.[A-Za-z0-9_-]{1,4096}\.[A-Za-z0-9_-]{1,2048})\z/

  HEALTH_DEPENDENCIES_PATH = %r{\A/health/dependencies(?:\.[^/]+)?/?\z}

  def self.request_origin(request)
    request.get_header("HTTP_ORIGIN")
  end

  # The Clerk session of a bearer token that verifies (signature, issuer,
  # expiry, authorized party), as a throttle key, so one restaurant's shared
  # Wi-Fi isn't one bucket. An unverified or forged token has no session
  # here and counts against the per-IP limits instead, so it can neither
  # mint fresh buckets nor spend someone else's. The per-IP backstop below
  # runs first, so a flood stops before any verification work.
  def self.throttle_session(request)
    request.env.fetch("payroll.throttle_session") do
      token = request.get_header("HTTP_AUTHORIZATION").to_s[BEARER_TOKEN, 1]
      payload = begin
        ClerkTokenVerifier.new.verify(token) if token
      rescue StandardError
        nil
      end
      sid = payload["sid"] if payload.is_a?(Hash)
      key = "session:#{Digest::SHA256.hexdigest(sid)}" if sid.is_a?(String) && CLERK_SESSION_PATTERN.match?(sid)
      request.env["payroll.throttle_session"] = key
    end
  end

  # /auth/me from a client subdomain that is registered and switched on. Any
  # other Origin, or any other auth route, keeps the ordinary auth limit.
  def self.tenant_auth?(request)
    TENANT_AUTH_PATH.match?(throttle_path(request)) && TenantSubdomainRegistry.allowed_origin?(request_origin(request))
  end

  # Employee app traffic, and the tenant site's /auth/me: counted per
  # signed-in session where there is one, under a much higher per-IP ceiling.
  def self.employee_session_traffic?(request)
    EMPLOYEE_PATH.match?(throttle_path(request)) || tenant_auth?(request)
  end

  # The tenant site's CORS preflights carry no session and are sent before
  # every call (max_age 0), so they count only against the per-IP backstop.
  def self.session_keyed?(request)
    employee_session_traffic?(request) && !request.options?
  end

  def self.session_or_ip(request)
    throttle_session(request) || throttle_ip(request)
  end

  def self.public_install_asset_path?(path)
    TenantSubdomainRegistry::MANIFEST_PATH.match?(path) || TenantSubdomainRegistry::ICON_PATH.match?(path)
  end

  throttle("api/ip", limit: ENV.fetch("API_THROTTLE_LIMIT", 300).to_i, period: 1.minute) do |request|
    path = throttle_path(request)
    if (path == "/api" || path.start_with?("/api/")) &&
        !INTERNAL_PATH.match?(path) &&
        !employee_session_traffic?(request) &&
        !public_install_asset_path?(path)
      throttle_ip(request)
    end
  end

  # Server-to-server Tax staff verification (#866): Tax calls from one outbound
  # IP, so /api/v1/internal/ bypasses api/ip (300/min) and uses a generous
  # internal ceiling instead.
  throttle("internal_tax_staff_verify/ip", limit: ENV.fetch("INTERNAL_TAX_STAFF_VERIFY_THROTTLE_LIMIT", 3000).to_i, period: 1.minute) do |request|
    throttle_ip(request) if INTERNAL_TAX_STAFF_VERIFY_PATH.match?(throttle_path(request))
  end

  # The early, unauthenticated backstop for every session-keyed employee and
  # tenant /auth/me request and its preflight: a full shift browsing at once
  # stays well under it. It comes before any limit that verifies a token.
  throttle("employee_session_traffic/ip", limit: 3000, period: 1.minute) do |request|
    throttle_ip(request) if employee_session_traffic?(request) && !employee_activation?(request)
  end

  throttle("auth/ip", limit: ENV.fetch("AUTH_THROTTLE_LIMIT", 20).to_i, period: 1.minute) do |request|
    next unless AUTH_PATH.match?(throttle_path(request))
    next if tenant_auth?(request) && (request.options? || throttle_session(request))

    throttle_ip(request)
  end

  throttle("auth/session", limit: ENV.fetch("AUTH_THROTTLE_LIMIT", 20).to_i, period: 1.minute) do |request|
    throttle_session(request) if tenant_auth?(request) && !request.options?
  end

  throttle("employee_terms/ip", limit: 60, period: 1.minute) do |request|
    throttle_ip(request) if TenantSubdomainRegistry::TERMS_PATH.match?(throttle_path(request))
  end

  throttle("tenant_branding/ip", limit: 120, period: 1.minute) do |request|
    throttle_ip(request) if TenantSubdomainRegistry::BRANDING_PATH.match?(throttle_path(request))
  end

  throttle("tax_portal_branding/ip", limit: 120, period: 1.minute) do |request|
    throttle_ip(request) if TaxPortalOriginRegistry::BRANDING_PATH.match?(throttle_path(request))
  end

  # Dedicated buckets for PWA install assets so ~60 employees on one restaurant
  # Wi-Fi can install at once (1 manifest + up to 4-6 icons per phone) without
  # crowding ordinary branding/logo loads, while keeping R2 reads bounded.
  throttle("tenant_manifest/ip", limit: 180, period: 1.minute) do |request|
    throttle_ip(request) if TenantSubdomainRegistry::MANIFEST_PATH.match?(throttle_path(request))
  end

  # Logo URLs are content-addressed and cached by browsers, so a shift on one
  # shared Wi-Fi asks for the original logo about once per phone.
  throttle("tenant_logo/ip", limit: 120, period: 1.minute) do |request|
    throttle_ip(request) if TenantSubdomainRegistry::LOGO_PATH.match?(throttle_path(request))
  end

  throttle("tenant_icons/ip", limit: 360, period: 1.minute) do |request|
    throttle_ip(request) if TenantSubdomainRegistry::ICON_PATH.match?(throttle_path(request))
  end

  # AIRE proxies every worker from its own servers, so the per-IP API limit is
  # shared. Also bound each worker's statement reads; PDFs are costlier.
  WORKER_STATEMENTS_PATH = %r{\A/api/v1/integrations/time_payroll/workers/([^/]+)/statements(?:/\d+(/pdf)?)?/?\z}

  throttle("worker_statements/worker", limit: ENV.fetch("WORKER_STATEMENT_THROTTLE_LIMIT", 60).to_i, period: 1.minute) do |request|
    match = WORKER_STATEMENTS_PATH.match(throttle_path(request))
    "#{throttle_ip(request)}:#{match[1].downcase}" if match
  end

  throttle("worker_statements/pdf", limit: ENV.fetch("WORKER_STATEMENT_PDF_THROTTLE_LIMIT", 20).to_i, period: 1.minute) do |request|
    match = WORKER_STATEMENTS_PATH.match(throttle_path(request))
    "#{throttle_ip(request)}:#{match[1].downcase}" if match && match[2]
  end

  # Site pin place search (p3.03) proxies a public geocoder; keep each
  # administrator's browser well inside its usage policy.
  PLACE_SEARCH_PATH = %r{\A/api/v1/(?:admin|client)/timekeeping_location_rules/place_search/?\z}

  throttle("place_search/ip", limit: 20, period: 1.minute) do |request|
    throttle_ip(request) if PLACE_SEARCH_PATH.match?(throttle_path(request))
  end

  # Legacy Tax URL redirector (p4.06): a person follows a bookmark or two; a
  # bot walking legacy IDs is held to this per-IP ceiling.
  throttle("legacy_tax_redirect/ip", limit: ENV.fetch("LEGACY_TAX_REDIRECT_THROTTLE_LIMIT", 30).to_i, period: 1.minute) do |request|
    throttle_ip(request) if TaxMigration::LegacyRedirect::PATH.match?(throttle_path(request))
  end

  # Public Website forms (#988): a person sends a handful of messages; a bot
  # sends many. Both limits are per IP across every site.
  def self.website_form_post?(request)
    request.post? && WebsiteHostRegistry::PUBLIC_FORMS_PATH.match?(throttle_path(request))
  end

  throttle("website_forms/ip", limit: ENV.fetch("WEBSITE_FORM_THROTTLE_LIMIT", 5).to_i, period: 1.minute) do |request|
    throttle_ip(request) if website_form_post?(request)
  end

  throttle("website_forms/ip_hourly", limit: ENV.fetch("WEBSITE_FORM_HOURLY_THROTTLE_LIMIT", 20).to_i, period: 1.hour) do |request|
    throttle_ip(request) if website_form_post?(request)
  end

  EMPLOYEE_ACTIVATION_PATH = %r{\A/api/v1/employee/(?:activate|activation|invites|invitations|links/(?:claim|reactivate))(?:[/.]|\z)}
  EMPLOYEE_PDF_PATH = %r{\A/api/v1/employee/(?:.*/)?(?:pdf(?:[/.]|\z)|[^/]+\.pdf\z)}
  EMPLOYEE_DOCUMENT_DOWNLOAD_PATH = %r{\A/api/v1/employee/(?:pay_stubs|w[-_]?2s?)(?:/[^/]+)*/download(?:\.[^/]+)?\z}
  KIOSK_PATH = %r{\A/api/v1/kiosk(?:/|\.[^/]+\z|\z)}
  ACTIVATION_BODY_LIMIT = 4096

  def self.employee_activation?(request)
    request.post? && EMPLOYEE_ACTIVATION_PATH.match?(throttle_path(request))
  end

  def self.activation_payload_status(request)
    return 415 unless request.media_type == "application/json"
    return 413 if request.content_length.to_i > ACTIVATION_BODY_LIMIT

    input = request.body
    return 400 unless input.respond_to?(:rewind)

    begin
      body = input.read(ACTIVATION_BODY_LIMIT + 1).to_s
      return 413 if body.bytesize > ACTIVATION_BODY_LIMIT

      params = JSON.parse(body)
      return 400 unless params.is_a?(Hash)
      # The check reads the JSON body only; naming its fields in the query
      # string too could make layers disagree, so it is refused outright.
      return 400 if EmployeeLinks::Credentials.conflicting_query?(request.GET)

      # The emailed token or the printed code, chosen by the very rule the
      # check uses, so this limit always counts the credential it verifies.
      credential = EmployeeLinks::Credentials.select(token: params["token"], code: params["code"])
      return 400 unless credential

      request.env["payroll.activation_token_digest"] = credential.throttle_key
      nil
    rescue JSON::ParserError, Rack::QueryParser::ParameterTypeError, Rack::QueryParser::InvalidParameterError
      400
    ensure
      input.rewind
    end
  end

  blocklist("employee/activation_payload") do |request|
    if employee_activation?(request)
      request.env["payroll.activation_payload_status"] = activation_payload_status(request)
    end
  end

  self.blocklisted_responder = lambda do |request|
    status = request.env["payroll.activation_payload_status"]
    next Rack::Attack::Configuration::DEFAULT_BLOCKLISTED_RESPONDER.call(request) unless status

    [ status, json_response_headers(request), [ { error: "Invalid activation request" }.to_json ] ]
  end

  # Sign-up and claim have their own limits below.
  throttle("employee/session", limit: 120, period: 1.minute) do |request|
    if session_keyed?(request) && EMPLOYEE_PATH.match?(throttle_path(request)) && !employee_activation?(request)
      session_or_ip(request)
    end
  end

  W9_CREDENTIAL = /\A[A-Za-z0-9_-]{43}\z/
  W9_LINK_PATH = %r{\A/api/v1/public/w9_invites/(exchange|send_otp|verify_otp|not_meant_for_me)/?\z}
  W9_TIN_PATH = %r{\A/api/v1/(public/w9_invites|employee/w9)/(preview|sign)/?\z}
  ASSISTED_W4_PATH = %r{\A/api/v1/assisted_w4/sessions/(redeem|ack|abort|step|sign|cancel)/?\z}

  # W-4 invites from the forms tracker: one person at a time, or a batch.
  # Each send emails a worker, so a runaway client stops well before the
  # per-company daily cap (OnboardingForms::Batch::DAILY_CAP) is reached.
  # The routes take no format suffix (format: false), and any suffix is
  # throttled here too, so a ".json" or ".foo-bar" never skips the limit.
  FORMS_TRACKER_SEND_PATH = %r{\A/api/v1/(?:admin|client)/forms_tracker/\d+/(?:employees/\d+/w4_invite|batches)(?:\.[^/]+)?/?\z}i

  throttle("forms_tracker_send/session", limit: 30, period: 1.minute) do |request|
    session_or_ip(request) if request.post? && FORMS_TRACKER_SEND_PATH.match?(throttle_path(request))
  end

  # The hours report check reads an uploaded PDF each time a client picks a
  # file; a person picks a few, never dozens, a minute.
  HOURS_REPORT_CHECK_PATH = %r{\A/api/v1/client/payroll_submission_periods/[^/]+/check_hours_report(?:\.[^/]+)?/?\z}i

  throttle("hours_report_check/session", limit: ENV.fetch("HOURS_REPORT_CHECK_THROTTLE_LIMIT", 20).to_i, period: 1.minute) do |request|
    session_or_ip(request) if request.post? && HOURS_REPORT_CHECK_PATH.match?(throttle_path(request))
  end

  throttle("assisted_w4/ip", limit: 60, period: 1.minute) do |request|
    throttle_ip(request) if ASSISTED_W4_PATH.match?(throttle_path(request)) && !request.options?
  end

  throttle("assisted_w4/credential", limit: 30, period: 1.minute) do |request|
    if ASSISTED_W4_PATH.match?(throttle_path(request)) && !request.options?
      token = (request.get_header("HTTP_X_ASSISTED_W4_SESSION").presence ||
        request.get_header("HTTP_X_ASSISTED_W4_GRANT")).to_s[W9_CREDENTIAL]
      Digest::SHA256.hexdigest(token) if token
    end
  end

  { "exchange" => 60, "send_otp" => 25, "verify_otp" => 40, "not_meant_for_me" => 40 }.each do |action, limit|
    throttle("w9/#{action}_ip", limit: limit, period: 15.minutes) do |request|
      throttle_ip(request) if request.post? && throttle_path(request)[W9_LINK_PATH, 1] == action
    end
  end

  # Opening the link again starts a new link session, so the limits on one
  # invite (codes sent, wrong codes) are W9InviteService's, on the invite row.
  { "send_otp" => 5, "verify_otp" => 10 }.each do |action, limit|
    throttle("w9/#{action}_session", limit: limit, period: 15.minutes) do |request|
      if request.post? && throttle_path(request)[W9_LINK_PATH, 1] == action
        token = request.get_header("HTTP_X_W9_LINK_SESSION").to_s[W9_CREDENTIAL]
        Digest::SHA256.hexdigest(token) if token
      end
    end
  end

  throttle("w9/tin_ip", limit: 60, period: 1.minute) do |request|
    throttle_ip(request) if request.post? && W9_TIN_PATH.match?(throttle_path(request))
  end

  throttle("w9/tin_session", limit: 10, period: 1.minute) do |request|
    match = W9_TIN_PATH.match(throttle_path(request)) if request.post?
    if match && match[1] == "employee/w9"
      throttle_session(request)
    elsif match
      # The presented secret is unguessable. Hash it before storing a bucket
      # key. The controller independently verifies that it belongs to the invite.
      token = request.get_header("HTTP_X_W9_SESSION_TOKEN").to_s[W9_CREDENTIAL]
      Digest::SHA256.hexdigest(token) if token
    end
  end

  # The app's taxpayer number step (piece 3b) checks a number before the
  # last step. Its own limits: a careful person correcting a few typos checks
  # a handful of times, never 30 in 15 minutes; a shared Wi-Fi with several
  # contractors stays well under the per-IP limit.
  W9_CHECK_TIN_PATH = %r{\A/api/v1/employee/w9/check_tin(?:\.[^/]+)?/?\z}

  throttle("w9/check_tin_session", limit: 30, period: 15.minutes) do |request|
    throttle_session(request) if request.post? && W9_CHECK_TIN_PATH.match?(throttle_path(request))
  end

  throttle("w9/check_tin_ip", limit: 150, period: 15.minutes) do |request|
    throttle_ip(request) if request.post? && W9_CHECK_TIN_PATH.match?(throttle_path(request))
  end

  # The emailed W-4 link (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md §6):
  # the W-9 link's numbers. The per-link code limits live on the link row.
  W4_LINK_PATH = %r{\A/api/v1/public/w4_invites/(exchange|send_otp|verify_otp|not_meant_for_me)/?\z}
  W4_FORM_PATH = %r{\A/api/v1/public/w4_invites/(draft|save_step|confirm|sign)/?\z}

  { "exchange" => 60, "send_otp" => 25, "verify_otp" => 40, "not_meant_for_me" => 40 }.each do |action, limit|
    throttle("w4link/#{action}_ip", limit: limit, period: 15.minutes) do |request|
      throttle_ip(request) if request.post? && throttle_path(request)[W4_LINK_PATH, 1] == action
    end
  end

  { "send_otp" => 5, "verify_otp" => 10 }.each do |action, limit|
    throttle("w4link/#{action}_session", limit: limit, period: 15.minutes) do |request|
      if request.post? && throttle_path(request)[W4_LINK_PATH, 1] == action
        token = request.get_header("HTTP_X_W4_LINK_SESSION").to_s[W9_CREDENTIAL]
        Digest::SHA256.hexdigest(token) if token
      end
    end
  end

  throttle("w4link/form_ip", limit: 60, period: 1.minute) do |request|
    throttle_ip(request) if request.post? && W4_FORM_PATH.match?(throttle_path(request))
  end

  throttle("w4link/form_session", limit: 30, period: 1.minute) do |request|
    if request.post? && W4_FORM_PATH.match?(throttle_path(request))
      # Hashed before it becomes a bucket key; the controller checks it belongs to the link.
      token = request.get_header("HTTP_X_W4_SESSION_TOKEN").to_s[W9_CREDENTIAL]
      Digest::SHA256.hexdigest(token) if token
    end
  end

  # A shift signing up together on one Wi-Fi stays under this; each invite's
  # own token or code, and each signed-in session, keep the strict limits.
  throttle("employee/activation_ip", limit: 150, period: 15.minutes) do |request|
    throttle_ip(request) if employee_activation?(request)
  end

  # The password step of a phone sign-in. The limits that count are in
  # EmployeeLinks::PhoneSignInAttempts, shared by every process; these stop a
  # flood from one network early and bound the threads its refusals hold. A
  # shift signing in on one Wi-Fi stays under them.
  EMPLOYEE_PHONE_SIGN_IN_PATH = %r{\A/api/v1/employee/phone_sign_in(?:[/.]|\z)}

  throttle("employee/phone_sign_in_ip", limit: 100, period: 15.minutes) do |request|
    EmployeeLinks::PhoneSignInAttempts.network(throttle_ip(request)) if request.post? && EMPLOYEE_PHONE_SIGN_IN_PATH.match?(throttle_path(request))
  end

  throttle("employee/phone_sign_in_burst", limit: 20, period: 1.minute) do |request|
    EmployeeLinks::PhoneSignInAttempts.network(throttle_ip(request)) if request.post? && EMPLOYEE_PHONE_SIGN_IN_PATH.match?(throttle_path(request))
  end

  throttle("employee/activation_token", limit: 5, period: 15.minutes) do |request|
    request.env["payroll.activation_token_digest"]
  end

  throttle("employee/activation_session", limit: 10, period: 15.minutes) do |request|
    throttle_session(request) if employee_activation?(request)
  end

  def self.employee_pdf?(request)
    path = throttle_path(request)
    EMPLOYEE_PDF_PATH.match?(path) || EMPLOYEE_DOCUMENT_DOWNLOAD_PATH.match?(path)
  end

  throttle("employee/pdf", limit: 15, period: 1.minute) do |request|
    session_or_ip(request) if employee_pdf?(request) && !request.options?
  end

  throttle("employee/pdf_ip", limit: 300, period: 1.minute) do |request|
    throttle_ip(request) if employee_pdf?(request)
  end

  throttle("kiosk/ip", limit: 60, period: 1.minute) do |request|
    throttle_ip(request) if KIOSK_PATH.match?(throttle_path(request))
  end

  # Kiosk sign-in (spec 8.9), on top of kiosk/ip. The device key is a digest
  # of the paired device token, so the throttle store never holds the token.
  KIOSK_SESSIONS_PATH = %r{\A/api/v1/kiosk/sessions/?\z}

  def self.kiosk_sign_in?(request)
    request.post? && KIOSK_SESSIONS_PATH.match?(throttle_path(request))
  end

  def self.kiosk_device_digest(request)
    token = request.get_header("HTTP_X_KIOSK_DEVICE_TOKEN").to_s.strip
    "kiosk-device:#{Digest::SHA256.hexdigest(token)}" if token.present?
  end

  throttle("kiosk/sessions/device", limit: 12, period: 1.minute) do |request|
    kiosk_device_digest(request) if kiosk_sign_in?(request)
  end

  throttle("kiosk/sessions/ip", limit: 30, period: 1.minute) do |request|
    throttle_ip(request) if kiosk_sign_in?(request)
  end

  # Emailed pay stub links (#880): the token is the only credential, so a
  # caller gets a few tries a minute, not enough to guess one.
  throttle("statement_links/ip", limit: 20, period: 1.minute) do |request|
    throttle_ip(request) if TenantSubdomainRegistry::STATEMENT_LINK_PATH.match?(throttle_path(request))
  end

  # Staged Public Personal Tax Intake (#987): anonymous submissions per IP
  # (a walk-in kiosk shares the office IP), uploads per IP and per upload
  # token (a digest, so the store never holds the token).
  def self.tax_intake_post?(request)
    request.post? && WebsiteHostRegistry::TAX_INTAKE_PATH.match?(throttle_path(request))
  end

  def self.tax_intake_submission?(request)
    tax_intake_post?(request) && !throttle_path(request).include?("/documents")
  end

  # A front-desk tablet code (TaxIntakeOfficeToken, made by a Tax admin)
  # moves the submission from the anonymous per-IP bucket to the
  # organization's front-desk bucket. This is identity, not IP: on Render
  # every request resolves to a Cloudflare hop, so the office's IP can't be
  # recognized. A missing, invalid or expired code, or any error while
  # checking it, keeps the ordinary per-IP limit.
  def self.tax_intake_office_key(request)
    request.env.fetch("payroll.tax_intake_office_key") do
      request.env["payroll.tax_intake_office_key"] = TaxIntakeOfficeToken.throttle_key(request)
    end
  rescue StandardError
    nil
  end

  throttle("tax_intake/submissions_ip", limit: ENV.fetch("TAX_INTAKE_SUBMISSION_THROTTLE_LIMIT", 30).to_i, period: 1.hour) do |request|
    throttle_ip(request) if tax_intake_submission?(request) && tax_intake_office_key(request).nil?
  end

  throttle("tax_intake/submissions_office", limit: ENV.fetch("TAX_INTAKE_OFFICE_SUBMISSION_THROTTLE_LIMIT", 300).to_i, period: 1.hour) do |request|
    tax_intake_office_key(request) if tax_intake_submission?(request)
  end

  throttle("tax_intake/uploads_ip", limit: ENV.fetch("TAX_INTAKE_UPLOAD_THROTTLE_LIMIT", 120).to_i, period: 15.minutes) do |request|
    throttle_ip(request) if tax_intake_post?(request) && throttle_path(request).include?("/documents")
  end

  throttle("tax_intake/uploads_token", limit: 30, period: 15.minutes) do |request|
    if tax_intake_post?(request) && throttle_path(request).include?("/documents")
      token = request.get_header("HTTP_X_TAX_INTAKE_UPLOAD_TOKEN").to_s
      Digest::SHA256.hexdigest(token) if token.present? && token.length <= TaxIntakeUploadToken::MAX_LENGTH
    end
  end

  # Public dependency probe: throttle per IP so an external caller cannot force
  # repeated database/cache checks (especially on the smaller employee pool).
  # Keep /up completely untouched for load-balancer liveness checks.
  throttle("health_dependencies/ip", limit: ENV.fetch("HEALTH_DEPENDENCIES_THROTTLE_LIMIT", 60).to_i, period: 1.minute) do |request|
    throttle_ip(request) if HEALTH_DEPENDENCIES_PATH.match?(throttle_path(request))
  end

  # Throttled and rejected responses never reach Rack::Cors, so they carry the
  # same CORS answer it would give: static origins, and a registered client
  # subdomain on the paths it may call (credentials only on portal paths).
  def self.json_response_headers(request)
    headers = { "content-type" => "application/json", "cache-control" => "no-store", "vary" => "Origin" }
    origin = request_origin(request)
    if PayrollCors.static_origin?(origin)
      headers["access-control-allow-origin"] = origin
      headers["access-control-allow-credentials"] = "true"
      headers["access-control-expose-headers"] = PayrollCors::EXPOSED_HEADERS.join(", ")
    elsif TenantSubdomainRegistry.client_origin?(origin) && PayrollCors.tenant_origin_allowed?(origin, request.env)
      headers["access-control-allow-origin"] = origin
      if TenantSubdomainRegistry::PORTAL_PATH.match?(throttle_path(request))
        headers["access-control-allow-credentials"] = "true"
        headers["access-control-expose-headers"] = PayrollCors::EXPOSED_HEADERS.join(", ")
      end
    elsif TaxPortalOriginRegistry.portal_origin?(origin) && PayrollCors.tax_portal_origin_allowed?(origin, request.env)
      headers["access-control-allow-origin"] = origin
      headers["access-control-allow-credentials"] = "true"
      headers["access-control-expose-headers"] = PayrollCors::EXPOSED_HEADERS.join(", ")
    elsif PayrollCors.website_form_origin_allowed?(origin, request.env)
      headers["access-control-allow-origin"] = origin
    elsif PayrollCors.public_tax_intake_origin_allowed?(origin, request.env)
      # The shared public-host snapshot, never a query per visitor hostname.
      headers["access-control-allow-origin"] = origin
      headers["access-control-expose-headers"] = "Retry-After"
    end

    headers
  end

  self.throttled_responder = lambda do |request|
    match_data = request.env["rack.attack.match_data"] || {}
    retry_after = match_data[:period].to_i
    headers = json_response_headers(request).merge("retry-after" => retry_after.to_s)

    [ 429, headers, [ { error: "Too many requests", retry_after_seconds: retry_after }.to_json ] ]
  end
end

# A throttled request must never reach the tenant origin lookup, even for OPTIONS.
Rails.application.config.middleware.move_before Rack::Cors, Rack::Attack
