# frozen_string_literal: true

module EmployeeLinks
  # Remembers that a device has given one login's right password before. It
  # opens nothing: the password and the text code are still needed. It only
  # gives that device its own count of tries (PhoneSignInAttempts), so someone
  # else's guesses at the number can't lock its owner out.
  module PhoneSignInDevice
    PURPOSE = "employee_phone_sign_in_device"
    LIFETIME = 180.days
    MAX_LENGTH = 1_024

    module_function

    def issue(user)
      verifier.generate({ "login" => login_mark(user), "id" => SecureRandom.hex(16) }, expires_in: LIFETIME, purpose: PURPOSE)
    end

    # This device's ID for this login, or nil for anyone else's.
    def id_for(user, token)
      return unless user && token.is_a?(String) && token.length <= MAX_LENGTH

      data = verifier.verified(token, purpose: PURPOSE)
      "#{user.id}:#{data['id']}" if data.is_a?(Hash) && data["login"] == login_mark(user) && data["id"].is_a?(String)
    end

    # The mark sits in a browser, so it names its login only by a digest.
    def login_mark(user)
      OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "#{PURPOSE}:#{user.id}")
    end

    def verifier
      Rails.application.message_verifier(PURPOSE)
    end
  end
end
