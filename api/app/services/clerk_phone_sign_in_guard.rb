# frozen_string_literal: true

require "net/http"

# Phone sign-in is a password, then a text code to the same phone
# (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §4). That is two factors only while
# Clerk never takes a text code to a phone as a *first* factor: no phone
# code sign-in and no password reset by phone, or a SIM swap alone would pass
# both steps. This reads the instance's own public sign-in settings (the
# Frontend API environment every browser loads) and answers true only when
# the phone is a sign-in identifier, a text code is its second factor, its
# list of first factors is empty, and passwords are on.
#
# A pass is cached for CACHE_TTL; a refusal or an unreadable answer isn't,
# and refuses (fails closed). Either answer holds for the rest of the request
# (Current), so callers warm it before taking row locks. It guards phone
# sign-ups and phone logins only.
module ClerkPhoneSignInGuard
  CACHE_TTL = 2.minutes
  CACHE_KEY = "clerk_phone_sign_in_guard"
  TIMEOUT = 5
  USER_AGENT = "cornerstone-payroll-phone-sign-in-guard"

  module_function

  def safe?(issuer: default_issuer, cache: Rails.cache, fetch: method(:fetch_user_settings))
    known = Current.clerk_phone_sign_in_safe
    return known unless known.nil?

    Current.clerk_phone_sign_in_safe = check(issuer, cache, fetch)
  end

  def check(issuer, cache, fetch)
    return false if issuer.blank?

    key = "#{CACHE_KEY}:#{Digest::SHA256.hexdigest(issuer)}"
    return true if read(cache, key)

    result = settings_safe?(fetch.call(issuer), restricted: !development_instance?(issuer))
    write(cache, key) if result
    result
  rescue StandardError => e
    Rails.logger.warn("[ClerkPhoneSignInGuard] Couldn't read Clerk's sign-in settings: #{e.class}")
    false
  end

  # restricted: production must stay invite-only, so phone sign-up only ever
  # happens through Payroll; a development instance (staging and local) may
  # be open.
  def settings_safe?(user_settings, restricted: true)
    return false unless user_settings.is_a?(Hash)
    return false if restricted && user_settings.dig("sign_up", "mode") != "restricted"

    phone = user_settings.dig("attributes", "phone_number")
    password = user_settings.dig("attributes", "password")
    phone.is_a?(Hash) && password.is_a?(Hash) && password["enabled"] == true &&
      phone["enabled"] == true && phone["used_for_first_factor"] == true &&
      phone["first_factors"].is_a?(Array) && phone["first_factors"].empty? &&
      phone["used_for_second_factor"] == true && Array(phone["second_factors"]).include?("phone_code")
  end

  def development_instance?(issuer)
    URI(issuer).host.to_s.end_with?(".clerk.accounts.dev")
  rescue URI::InvalidURIError
    false
  end

  # The Frontend API origin, as token verification uses it (CLERK_ISSUER).
  def default_issuer
    ClerkTokenVerifier.normalize_origin(ENV["CLERK_ISSUER"])
  end

  # A development instance's Frontend API needs a dev browser token first.
  def fetch_user_settings(issuer)
    query = ""
    if development_instance?(issuer)
      dev = request(Net::HTTP::Post, "#{issuer}/v1/dev_browser")
      token = dev["token"] || dev["id"] if dev.is_a?(Hash)
      query = "?#{URI.encode_www_form(__clerk_db_jwt: token)}" if token.is_a?(String)
    end
    environment = request(Net::HTTP::Get, "#{issuer}/v1/environment#{query}")
    environment["user_settings"] if environment.is_a?(Hash)
  end

  def request(method, url)
    uri = URI(url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = http.read_timeout = http.write_timeout = TIMEOUT
    req = method.new(uri)
    req["User-Agent"] = USER_AGENT
    response = http.request(req)
    JSON.parse(response.body) if response.is_a?(Net::HTTPSuccess)
  end

  def read(cache, key)
    cache&.read(key) == true
  rescue StandardError
    false
  end

  def write(cache, key)
    cache&.write(key, true, expires_in: CACHE_TTL)
  rescue StandardError
    nil
  end
end
