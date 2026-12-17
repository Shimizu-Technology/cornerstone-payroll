# frozen_string_literal: true

module EmployeeLinks
  # Counts wrong phone sign-ins per typed number (EmployeeLinks::PhoneSignIn).
  # Clerk neither counts nor limits the password checks Payroll's server asks
  # for, so this is the limit: LIMIT tries in an hour, then none until the
  # hour is up. Every number is counted the same way, whether or not it has a
  # login, so being stopped says nothing about it.
  #
  # Counted before the check, so simultaneous guesses can't slip past. A store
  # that can't count (nil) refuses the try.
  class PhoneSignInAttempts
    LIMIT = 10
    WINDOW = 1.hour

    def initialize(phone, cache: Rails.cache, now: Time.current)
      @cache = cache
      @now = now
      digest = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "phone_sign_in:#{phone}")
      @key = "phone_sign_in_attempts:#{digest}:#{now.to_i / WINDOW.to_i}"
    end

    # :ok, :limited, or :unavailable.
    def take
      count = @cache.increment(@key, 1, expires_in: WINDOW + 1.minute)
      return :unavailable unless count.is_a?(Integer)

      count > LIMIT ? :limited : :ok
    rescue StandardError => e
      Rails.logger.error("[PhoneSignIn] Couldn't count a sign-in try: #{e.class}")
      :unavailable
    end

    def clear
      @cache.delete(@key)
    rescue StandardError
      nil
    end

    def retry_after
      WINDOW.to_i - (@now.to_i % WINDOW.to_i)
    end
  end
end
