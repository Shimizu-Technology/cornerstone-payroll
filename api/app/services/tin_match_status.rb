# frozen_string_literal: true

# IRS TIN Matching status for a worker's current 1099 name and taxpayer ID
# (onboarding spec v5 §8.1). Staff record results they got from the IRS site;
# Payroll has no automatic connection (eligibility is an open question).
#
# - "match" or "mismatch": the newest recorded result for the current name and
#   TIN. A mismatch blocks the 1099 sign-off (YearEnd::Checklist).
# - "not_checked": no result for the current name and TIN. Changing either one
#   makes an older result stop counting. A warning only.
# - "no_tin": nothing to check yet.
module TinMatchStatus
  NAME_DOMAIN = "employee-tin-match-name:v1:"
  STATUSES = %w[match mismatch not_checked no_tin].freeze

  class Invalid < StandardError; end

  module_function

  def for(employee)
    subject = subject_for(employee)
    return "no_tin" unless subject

    latest_result(employee, subject)&.result || "not_checked"
  rescue KeyError
    "not_checked"
  end

  def record!(employee:, actor:, result:, source:, checked_on:, &revalidate_write_access)
    raise Invalid, "Choose match or mismatch." unless EmployeeTinMatchResult::RESULTS.include?(result.to_s)
    raise Invalid, "Choose where the result came from." unless EmployeeTinMatchResult::SOURCES.include?(source.to_s)

    date = parse_date!(checked_on)
    ApplicationRecord.transaction do
      Company.lock.find(employee.company_id)
      revalidate_write_access&.call
      locked = Employee.where(company_id: employee.company_id).lock.find(employee.id)
      subject = subject_for(locked)
      raise Invalid, "This worker has no taxpayer ID to check." unless subject

      row = EmployeeTinMatchResult.create!(
        company_id: locked.company_id, employee: locked, recorded_by_user: actor, created_at: Time.current,
        result: result.to_s, source: source.to_s, checked_on: date, **keys_for(subject)
      )
      AuditLog.record!(user: actor, company_id: locked.company_id, organization_id: locked.company.organization_id,
        action: "employee_tin_match#recorded", record_type: "EmployeeTinMatchResult", record_id: row.id,
        event_category: "compliance",
        metadata: { employee_id: locked.id, result: row.result, source: row.source, checked_on: date.iso8601,
                    tin_type: row.tin_type })
      row
    end
  end

  # The name and TIN the 1099 would carry: the business name for a business
  # contractor, otherwise the legal name.
  def subject_for(employee)
    tin = Rails.logger.silence { employee.form_1099_tin }
    return nil unless tin

    digits = tin[:digits]
    tin_type = if tin[:type] == "EIN" then "ein"
    elsif W9TinFingerprint.itin_digits?(digits) then "itin"
    else "ssn"
    end
    name = employee.business_contractor? && employee.business_name.present? ? employee.business_name : employee.legal_name
    { tin_type: tin_type, digits: digits, name: name.to_s }
  end

  def latest_result(employee, subject)
    EmployeeTinMatchResult.where(company_id: employee.company_id, employee_id: employee.id, **keys_for(subject))
      .order(created_at: :desc, id: :desc).first
  end

  def keys_for(subject, version: W9TinFingerprint::CURRENT_VERSION)
    {
      tin_type: subject.fetch(:tin_type),
      tin_fingerprint: W9TinFingerprint.compute(subject.fetch(:digits), version: version),
      tin_fingerprint_key_version: version,
      name_hash: name_hash(subject.fetch(:name), version: version)
    }
  end

  # Keyed with the W-9 TIN fingerprint key under its own domain, so the hash
  # can't be matched against a name list without the key.
  def name_hash(name, version:)
    key = Rails.application.credentials[:"W9_TIN_FINGERPRINT_KEY_V#{Integer(version)}"]
    raise KeyError, "W-9 TIN fingerprint key version #{Integer(version)} is unavailable" if key.blank?

    normalized = name.to_s.unicode_normalize(:nfkc).upcase.gsub(/[^[:alnum:]&\- ]/, " ").squish
    OpenSSL::HMAC.hexdigest("SHA256", key, "#{NAME_DOMAIN}#{normalized}")
  end

  def parse_date!(value)
    date = value.is_a?(Date) ? value : Date.iso8601(value.to_s)
    raise Invalid, "The check date can't be in the future." if date > PayrollBusinessClock.today

    date
  rescue Date::Error
    raise Invalid, "Enter the date the IRS check was done."
  end
end
