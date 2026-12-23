# frozen_string_literal: true

# Apply guards for a complete Form W-9 (onboarding spec v5 §8.1). They run for
# staff and client managers alike, inside the audited TIN read
# (EmployeeTaxIdHistory.with_audited_w9_apply_tin), under the company and
# employee locks, before the contractor record changes.
#
# - The same taxpayer ID on another contractor record at this company stops
#   Apply and names that worker, so two 1099 payees never share one TIN (the
#   year-end PAYEE_DUPLICATE_TIN check, moved to Apply). A W-2 record for the
#   same person doesn't count: it never gets a 1099.
# - A W-9 whose taxpayer ID replaces a different one on file needs a tick, a
#   reason, and the version of the TIN on file that the review showed
#   (on_file_version), so the confirmation can't be applied to a TIN someone
#   changed since. Both last fours are shown on the review; the contractor is
#   emailed after the change commits (W9Notifications::TinReplacedNotice).
# - A paper W-9 confirms the TIN already on the profile, so only the duplicate
#   check applies (check_paper!).
module W9ApplyGuards
  REASON_MAX = 500
  ON_FILE_VERSION_DOMAIN = "w9-apply-on-file-tin:v1:"

  module_function

  # Returns nil, or { previous_last4:, reason: } when the TIN on file is replaced.
  def check!(employee:, verified_tin:, replacement:)
    digits = digits_of(verified_tin)
    raise W9ReviewDecision::Invalid, "The taxpayer ID on this W-9 couldn't be read. Mark it invalid and ask for a new one." unless digits

    if (other = duplicate_worker(employee, digits))
      raise W9ReviewDecision::Invalid,
        "#{worker_label(other)} already has this taxpayer ID at this company. Fix the other record, or mark this W-9 invalid."
    end

    previous = employee.form_1099_tin&.dig(:digits)
    return nil if previous.blank? || previous == digits

    confirm_replacement!(employee, previous, digits, replacement)
  end

  # Paper Apply: the profile's own TIN must not be another contractor's.
  def check_paper!(employee:)
    digits = employee.form_1099_tin&.dig(:digits)
    return unless digits && (other = duplicate_worker(employee, digits))

    raise W9ReviewDecision::Invalid,
      "#{worker_label(other)} already has this taxpayer ID at this company. Fix the other record before applying this W-9."
  end

  # An opaque version of the employee's TIN on file, shown with a replacement
  # on the review and required back with the confirmation: a hash of the
  # company, the employee, the TIN type and the TIN's keyed fingerprint, never
  # the TIN. Bound to the record, so one contractor's version can't confirm
  # another's replacement, and to the type, so an SSN re-entered as an EIN
  # with the same digits counts as a change. Raises KeyError when the key
  # can't be read.
  def on_file_version(employee)
    tin = employee.form_1099_tin
    return nil if tin.blank? || tin[:digits].blank?

    Digest::SHA256.hexdigest([
      ON_FILE_VERSION_DOMAIN, employee.company_id, employee.id, tin[:type].to_s.downcase,
      W9TinFingerprint::CURRENT_VERSION, W9TinFingerprint.compute(tin[:digits])
    ].join(":"))
  end

  # The other record in a duplicate-TIN message: its name, and its status and
  # record number, so two records with one name can be told apart
  # ("Sample Contractor (inactive, record #18)").
  def worker_label(other)
    details = [ (other.status unless other.active?), "record ##{other.id}" ].compact
    "#{other.display_name} (#{details.join(', ')})"
  end

  # Another contractor at this company whose 1099 TIN has these digits.
  def duplicate_worker(employee, digits)
    Rails.logger.silence do
      # An unsaved copy (a client-managed edit's candidate) is its original record, never a duplicate of it.
      own_id = employee.id || employee.intake_original_employee&.id
      Employee.where(company_id: employee.company_id, employment_type: "contractor").where.not(id: own_id)
        .where("ssn_encrypted IS NOT NULL OR contractor_ein IS NOT NULL")
        .find_each.find { |other| other.form_1099_tin&.dig(:digits) == digits }
    end
  end

  # Whether this W-9's TIN differs from the one on file, without reading the
  # W-9's TIN: its keyed fingerprint is compared with the one on file.
  # Display only (W9ReviewDetails); #check! decides with the TIN itself.
  # Raises KeyError when the key can't be read.
  def replaces_tin?(employee, submission)
    previous = employee.form_1099_tin&.dig(:digits)
    return false if previous.blank? || submission.tin_fingerprint.blank?

    !W9TinFingerprint.matches?(previous, fingerprint: submission.tin_fingerprint, version: submission.tin_fingerprint_key_version)
  end

  def confirm_replacement!(employee, previous, digits, replacement)
    # Read first: without the key the replacement can't be confirmed at all,
    # so staff get "try later" (503), not a request for a tick that the
    # review couldn't show them.
    current = begin
      on_file_version(employee)
    rescue KeyError
      raise W9ReviewDecision::Unavailable,
        "Payroll can't check the taxpayer ID on file right now, so this W-9 can't be applied yet. Try again later."
    end
    reason = replacement.to_h.symbolize_keys[:reason].to_s.strip
    confirmed = ActiveModel::Type::Boolean.new.cast(replacement.to_h.symbolize_keys[:confirmed]) == true
    unless confirmed && reason.present?
      raise W9ReviewDecision::Invalid,
        "This W-9 replaces the taxpayer ID ending #{previous.last(4)} with one ending #{digits.last(4)}. " \
        "Tick the box and give a reason to replace it."
    end
    seen = replacement.to_h.symbolize_keys[:on_file_version].to_s
    unless seen.present? && ActiveSupport::SecurityUtils.secure_compare(seen, current)
      raise W9ReviewDecision::Conflict,
        "The taxpayer ID on file changed after this review was opened. Reload the review and confirm the replacement again."
    end
    raise W9ReviewDecision::Invalid, "The reason must be #{REASON_MAX} characters or fewer." if reason.length > REASON_MAX
    raise W9ReviewDecision::Invalid, "Remove taxpayer IDs from the reason." if W9Digital.full_tin?(reason)

    begin
      HrTaskEvidence.reject_identifiers!(reason)
    rescue HrTaskWriter::Invalid => error
      raise W9ReviewDecision::Invalid, error.message
    end
    { previous_last4: previous.last(4), reason: reason }
  end

  def digits_of(value)
    digits = value.to_s.gsub(/\D/, "")
    digits if digits.length == 9
  end
end
