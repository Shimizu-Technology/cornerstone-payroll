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
    tin_problem(tin_type, value, demo: demo).nil?
  end

  # The first rule this number breaks for its type, or nil when it passes.
  # valid_for_type? is this with no problem, so the W-9's own check
  # (W9PayloadBuilder) and the number step's reason (W9TinCheck) share one
  # set of rules. Names a rule, never the number.
  def tin_problem(tin_type, value, demo: false)
    cleaned = digits(value)

    case tin_type.to_s
    when "ssn"
      return :not_nine_digits unless cleaned

      area = cleaned[0, 3].to_i
      return :ssn_area_zero unless area.positive?
      return :ssn_area_666 if area == 666
      return :ssn_area_nine if area >= 900 && !demo
      return :ssn_group_zero unless cleaned[3, 2].to_i.positive?
      return :ssn_serial_zero unless cleaned[5, 4].to_i.positive?
      :ssn_looks_like_itin if itin_digits?(cleaned)
    when "itin"
      return :not_nine_digits unless cleaned
      return :itin_first_digit unless cleaned.start_with?("9")
      return :itin_group unless ITIN_GROUPS.include?(cleaned[3, 2].to_i)
      :itin_serial_zero unless cleaned[5, 4].to_i.positive?
    when "ein"
      return :not_nine_digits unless cleaned
      return :ein_prefix_zero unless cleaned[0, 2].to_i.positive?
      :ein_suffix_zero unless cleaned[2, 7].to_i.positive?
    else
      :unknown_type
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

    OpenSSL::HMAC.hexdigest("SHA256", key(version), normalized)
  end

  # Every contractor taxpayer ID replacement needs this key (tax ID history),
  # not only the Digital W-9 flow. Development and test derive a stable key
  # from secret_key_base so a fresh checkout works without credentials, and so
  # does the local production copy (ops/local-prod: RAILS_ENV=production with
  # DEPLOYMENT_ENV=local, which LocalDeployment.validate! accepts). Hosted
  # production and staging require the credential and fail closed without it.
  def key(version, env: ENV)
    configured = Rails.application.credentials[:"W9_TIN_FINGERPRINT_KEY_V#{Integer(version)}"]
    return configured if configured.present?
    return derived_key(version) if Rails.env.local? || local_production_copy?(env)

    raise KeyError, "W-9 TIN fingerprint key version #{Integer(version)} is unavailable"
  end

  def derived_key(version)
    Rails.application.key_generator.generate_key("w9-tin-fingerprint-v#{Integer(version)}", 32)
  end

  def local_production_copy?(env)
    LocalDeployment.local?(env) && LocalDeployment.validate!(env: env)
  rescue LocalDeployment::ConfigurationError
    false
  end

  def matches?(value, fingerprint:, version:)
    return false if fingerprint.blank?

    candidate = compute(value, version: version)
    candidate.present? && ActiveSupport::SecurityUtils.secure_compare(candidate, fingerprint)
  end
end
