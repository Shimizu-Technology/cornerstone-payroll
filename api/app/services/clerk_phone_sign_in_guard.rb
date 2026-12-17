# frozen_string_literal: true

require "net/http"

# Phone sign-in is a password Payroll's server checks with Clerk, then a text
# code Clerk asks for (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §4). That is two
# factors only while nobody can start a Clerk sign-in from the phone itself.
# With phone sign-in on, Clerk resets a phone-only account's password by text
# and won't reserve its phone for the second step, and its settings show
# neither. So this reads the instance's own public sign-in settings (the
# Frontend API environment every browser loads) and answers true only when
# the phone is NOT a sign-in identifier, a text code is a second factor and
# never a first one, and passwords are on.
#
# Settings can't prove a sign-up works, so turning the company setting on also
# tries it all on a throwaway account (PhoneSignInReadiness).
#
# A pass is cached for CACHE_TTL; a refusal or an unreadable answer isn't,
# and refuses (fails closed). Either answer holds for the rest of the request
# (Current), so callers warm it before taking row locks. It guards phone
# sign-ups and phone logins only.
module ClerkPhoneSignInGuard
  CACHE_TTL = 2.minutes
  CACHE_KEY = "clerk_phone_sign_in_guard"
  TIMEOUT = 5
  MAX_BYTES = 512.kilobytes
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
      phone["enabled"] == true && phone["used_for_first_factor"] == false &&
      phone["first_factors"].is_a?(Array) && phone["first_factors"].empty? &&
      phone["used_for_second_factor"] == true && Array(phone["second_factors"]).include?("phone_code")
  end

  def development_instance?(issuer)
    URI(issuer).host.to_s.end_with?(".clerk.accounts.dev")
  rescue URI::InvalidURIError
    false
  end

  # The Frontend API origin, resolved exactly as token verification resolves it
  # (CLERK_ISSUER, else the publishable key or instance id).
  def default_issuer
    ClerkTokenVerifier.new.clerk_issuer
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

  # HTTPS only, bounded in time and size, like token verification's own
  # Clerk reads.
  def request(method, url)
    uri = URI(url)
    raise ArgumentError, "Clerk's Frontend API must be HTTPS" unless uri.is_a?(URI::HTTPS)

    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true
    http.open_timeout = http.read_timeout = http.write_timeout = TIMEOUT
    req = method.new(uri)
    req["User-Agent"] = USER_AGENT
    body = +""
    response = Timeout.timeout(TIMEOUT * 2) do
      http.request(req) do |res|
        res.read_body do |chunk|
          body << chunk
          raise IOError, "Clerk's answer is too large" if body.bytesize > MAX_BYTES
        end
      end
    end
    JSON.parse(body) if response.is_a?(Net::HTTPSuccess)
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
