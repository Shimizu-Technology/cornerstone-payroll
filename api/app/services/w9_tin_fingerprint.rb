# frozen_string_literal: true

module W9TinFingerprint
  CURRENT_VERSION = 1
  NINE_DIGITS = /\A[0-9]{9}\z/
  # IRS ITIN middle two-digit ranges: 50-65, 70-88, 90-92, 94-99
  ITIN_GROUPS = ((50..65).to_a + (70..88).to_a + (90..92).to_a + (94..99).to_a).freeze

  module_function

  def digits(value)
    cleaned = value.to_s.delete("- ")
    cleaned if NINE_DIGITS.match?(cleaned)
  end

  def valid_for_type?(tin_type, value, demo: false)
    cleaned = digits(value)
    return false unless cleaned

    case tin_type.to_s
    when "ssn"
      area = cleaned[0, 3].to_i
      group = cleaned[3, 2].to_i
      serial = cleaned[5, 4].to_i
      area.positive? && area != 666 && (area < 900 || demo) && group.positive? && serial.positive? && !itin_digits?(cleaned)
    when "itin"
      itin_digits?(cleaned)
    when "ein"
      prefix = cleaned[0, 2].to_i
      suffix = cleaned[2, 7].to_i
      prefix.positive? && suffix.positive?
    else
      false
    end
  end

  def itin_digits?(cleaned)
    return false unless cleaned.is_a?(String) && NINE_DIGITS.match?(cleaned)

    cleaned.start_with?("9") &&
      ITIN_GROUPS.include?(cleaned[3, 2].to_i) &&
      cleaned[5, 4].to_i.positive?
  end

  def format_tin(tin_type, value)
    cleaned = digits(value)
    return unless cleaned

    if tin_type.to_s == "ein"
      "#{cleaned[0, 2]}-#{cleaned[2, 7]}"
    else
      "#{cleaned[0, 3]}-#{cleaned[3, 2]}-#{cleaned[5, 4]}"
    end
  end

  def mask_tin(tin_type, last4)
    return "Applied For" if tin_type.to_s == "applied_for"
    return unless last4.to_s.match?(/\A[0-9]{4}\z/)

    if tin_type.to_s == "ein"
      "**-***#{last4}"
    else
      "***-**-#{last4}"
    end
  end

  def compute(value, version: CURRENT_VERSION)
    normalized = digits(value)
    return unless normalized

    key = Rails.application.credentials[:"W9_TIN_FINGERPRINT_KEY_V#{Integer(version)}"]
    raise KeyError, "W-9 TIN fingerprint key version #{Integer(version)} is unavailable" if key.blank?

    OpenSSL::HMAC.hexdigest("SHA256", key, normalized)
  end

  def matches?(value, fingerprint:, version:)
    return false if fingerprint.blank?

    candidate = compute(value, version: version)
    candidate.present? && ActiveSupport::SecurityUtils.secure_compare(candidate, fingerprint)
  end
end
