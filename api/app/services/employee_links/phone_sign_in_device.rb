# frozen_string_literal: true

module EmployeeLinks
  # Remembers that a device has finished a sign-in with one phone number, text
  # code included: only a signed-in session is given one (GET
  # /api/v1/employee/links), never the password alone. It opens nothing: the
  # password and the text code are still needed. It only gives that device its
  # own count of tries (PhoneSignInAttempts), so someone else's guesses at the
  # number can't lock its owner out.
  #
  # It names the number, not the login, so it can't show whether the login is
  # still open or its company still allows phone sign-in.
  module PhoneSignInDevice
    PURPOSE = "employee_phone_sign_in_device"
    LIFETIME = 180.days
    MAX_LENGTH = 1_024

    module_function

    def issue(phone)
      verifier.generate({ "number" => number_mark(phone), "id" => SecureRandom.hex(16) }, expires_in: LIFETIME, purpose: PURPOSE)
    end

    # This device's ID for this number, or nil for any other.
    def id_for(phone, token)
      return unless phone.present? && token.is_a?(String) && token.length <= MAX_LENGTH

      data = verifier.verified(token, purpose: PURPOSE)
      data["id"] if data.is_a?(Hash) && data["number"] == number_mark(phone) && data["id"].is_a?(String)
    end

    # The mark sits in a browser, so it names its number only by a digest.
    def number_mark(phone)
      OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "#{PURPOSE}:#{phone}")
    end

    def verifier
      Rails.application.message_verifier(PURPOSE)
    end
  end
end
