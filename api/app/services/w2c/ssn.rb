# frozen_string_literal: true

require "openssl"

module W2c
  # SSN handling for W-2c items. Raw digits stay inside encrypted columns;
  # everything that leaves the model uses #mask or #digest.
  module Ssn
    class InvalidSsn < StandardError; end

    MASK_PREFIX = "XXX-XX-"
    DIGEST_PURPOSE = "w2c-correction-ssn-digest-v1"

    module_function

    def normalize!(raw, label: "SSN")
      digits = raw.to_s.gsub(/[\s-]/, "")
      raise InvalidSsn, "#{label} must be 9 digits" unless digits.match?(/\A\d{9}\z/)

      digits
    end

    def digits(value)
      text = value.to_s.gsub(/\D/, "")
      text.length == 9 ? text : nil
    end

    def mask(value)
      digits = digits(value)
      digits ? "#{MASK_PREFIX}#{digits.last(4)}" : nil
    end

    # Keyed digest so fingerprints change when an SSN changes without the
    # 9-digit value being recoverable from the fingerprint.
    def digest(value)
      digits = digits(value)
      return nil unless digits

      OpenSSL::HMAC.hexdigest("SHA256", digest_key, digits)
    end

    def digest_key
      Rails.application.key_generator.generate_key(DIGEST_PURPOSE, 32)
    end
  end
end
