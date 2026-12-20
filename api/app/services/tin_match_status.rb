# frozen_string_literal: true

# IRS TIN Matching status for a worker's current 1099 name and taxpayer ID
# (onboarding spec v5 §8.1). Staff record results they got from the IRS site;
# Payroll has no automatic connection (eligibility is an open question).
#
# - "match" or "mismatch": the newest recorded result for the current name and
#   TIN. A mismatch blocks the 1099 sign-off (YearEnd::Checklist).
# - "not_checked": no result for the current name and TIN. Changing either one
#   makes an older result stop counting. A warning only.
# - "unavailable": results are recorded for this worker, but the key needed to
#   compare them with the current name and TIN can't be read. One of them may
#   be a mismatch, so it blocks the 1099 sign-off like a mismatch does.
# - "no_tin": nothing to check yet.
module TinMatchStatus
  NAME_DOMAIN = "employee-tin-match-name:v1:"
  SUBJECT_VERSION_DOMAIN = "employee-tin-match-subject:v1:"
  STATUSES = %w[match mismatch unavailable not_checked no_tin].freeze
  # Statuses that block the 1099 sign-off and mark the payee in the inputs
  # fingerprint (YearEnd::Checklist, Form1099InputsFingerprint).
  BLOCKING = %w[mismatch unavailable].freeze

  class Invalid < StandardError; end
  # The name or TIN changed after staff looked them up, so the result they
  # bring may be for someone else's identity.
  class SubjectChanged < StandardError; end

  module_function

  def for(employee)
    for_many([ employee ]).fetch(employee.id)
  end

  # { employee_id => status } with one query for all of them, and none when
  # none has a TIN. Each result is compared under its own key version, newest
  # first; one that can't be compared makes the status "unavailable" rather
  # than letting an older result (or none) stand in for it.
  def for_many(employees)
    subjects = employees.to_h { |employee| [ employee.id, subject_for(employee) ] }
    checkable = employees.select { |employee| subjects[employee.id] }
    rows = if checkable.empty?
      {}
    else
      EmployeeTinMatchResult.where(company_id: checkable.map(&:company_id).uniq, employee_id: checkable.map(&:id))
        .order(created_at: :desc, id: :desc)
        .pluck(:employee_id, :result, :tin_type, :tin_fingerprint, :tin_fingerprint_key_version, :name_hash)
        .group_by(&:first)
    end
    employees.to_h do |employee|
      subject = subjects[employee.id]
      [ employee.id, subject ? status_from(subject, rows.fetch(employee.id, [])) : "no_tin" ]
    end
  end

  def status_from(subject, rows)
    expected = {}
    rows.each do |_employee_id, result, tin_type, fingerprint, version, name_hash|
      keys = expected.fetch(version) do
        expected[version] = begin
          keys_for(subject, version: version)
        rescue KeyError
          nil
        end
      end
      return "unavailable" unless keys
      return result if keys.values_at(:tin_type, :tin_fingerprint, :name_hash) == [ tin_type, fingerprint, name_hash ]
    end
    "not_checked"
  end

  # An opaque version of the worker's current 1099 name and TIN: a hash of
  # the company, the worker and their keyed hashes, never the TIN or the
  # name. Staff read it with the status and send it back with the result, so
  # a result is recorded only for the worker and identity they looked up
  # (#record!); two contractors with the same name and TIN get different
  # versions.
  def subject_version(employee)
    subject = subject_for(employee)
    return nil unless subject

    keys = keys_for(subject)
    Digest::SHA256.hexdigest([
      SUBJECT_VERSION_DOMAIN, employee.company_id, employee.id,
      *keys.values_at(:tin_type, :tin_fingerprint_key_version, :tin_fingerprint, :name_hash)
    ].join(":"))
  end

  def record!(employee:, actor:, result:, source:, checked_on:, subject_version:, &revalidate_write_access)
    raise Invalid, "Choose match or mismatch." unless EmployeeTinMatchResult::RESULTS.include?(result.to_s)
    raise Invalid, "Choose where the result came from." unless EmployeeTinMatchResult::SOURCES.include?(source.to_s)

    date = parse_date!(checked_on)
    ApplicationRecord.transaction do
      Company.lock.find(employee.company_id)
      revalidate_write_access&.call
      locked = Employee.where(company_id: employee.company_id).lock.find(employee.id)
      subject = subject_for(locked)
      raise Invalid, "This worker has no taxpayer ID to check." unless subject
      raise Invalid, "Reload the worker's TIN check and try again." if subject_version.blank?
      unless ActiveSupport::SecurityUtils.secure_compare(subject_version.to_s, TinMatchStatus.subject_version(locked).to_s)
        raise SubjectChanged, "This worker's name or taxpayer ID changed after you looked it up. " \
                              "Check the current name and TIN with the IRS, then record that result."
      end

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
