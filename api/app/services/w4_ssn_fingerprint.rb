# frozen_string_literal: true

module W4SsnFingerprint
  class KeyUnavailable < KeyError; end

  CURRENT_VERSION = 1
  SSN_PATTERN = /\A[0-9]{9}\z/

  def self.digits(value)
    cleaned = value.to_s.delete("- ")
    cleaned if SSN_PATTERN.match?(cleaned)
  end

  def self.compute(value, version: CURRENT_VERSION)
    normalized = digits(value)
    return unless normalized

    key = Rails.application.credentials[:"W4_SSN_FINGERPRINT_KEY_V#{Integer(version)}"]
    raise KeyUnavailable, "W-4 SSN fingerprint key version #{Integer(version)} is unavailable" if key.blank?

    OpenSSL::HMAC.hexdigest("SHA256", key, normalized)
  end

  def self.matches?(value, fingerprint:, version:)
    candidate = compute(value, version: version)
    candidate.present? && ActiveSupport::SecurityUtils.secure_compare(candidate, fingerprint)
  end
end
