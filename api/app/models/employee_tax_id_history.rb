# frozen_string_literal: true

class EmployeeTaxIdHistory < ApplicationRecord
  self.table_name = "employee_tax_id_history"
  self.filter_attributes += [ :tin_encrypted, :tin_fingerprint, :w9_tin_key ]

  belongs_to :company
  belongs_to :employee
  encrypts :tin_encrypted

  def readonly?
    persisted? || super
  end

  def serializable_hash(*)
    {}
  end

  # This is part of the employee save transaction. Read the prior value after
  # taking the row lock so concurrent edits cannot skip the value they replace.
  def self.retain_replaced_ssn!(employee)
    previous = Employee.where(id: employee.id, company_id: employee.company_id).lock.pick(:ssn_encrypted)
    prior_digits = W4SsnFingerprint.digits(previous)
    return if prior_digits.nil? || prior_digits == W4SsnFingerprint.digits(employee.ssn_encrypted)

    fingerprints_by_version = EmployeeW4Signature.where(company_id: employee.company_id, employee_id: employee.id)
      .where("payload->>'ssn_last4' = ?", prior_digits.last(4))
      .pluck(Arel.sql("payload->>'ssn_fingerprint_key_version'"), Arel.sql("payload->>'ssn_fingerprint'"))
      .group_by(&:first)
    rows = fingerprints_by_version.filter_map do |version, fingerprints|
      digest = W4SsnFingerprint.compute(previous, version: version)
      next unless fingerprints.any? { |_, fingerprint| ActiveSupport::SecurityUtils.secure_compare(digest, fingerprint) }

      {
        company_id: employee.company_id, employee_id: employee.id, tin_type: "ssn",
        tin_fingerprint: digest, tin_fingerprint_key_version: Integer(version), tin_encrypted: previous,
        recorded_at: Time.current
      }
    end
    return if rows.empty?

    Rails.logger.silence { with_access("replace") { insert_all!(rows, returning: false) } }
  end

  # Copies W-4 SSN replacement history (w9_tin_key IS NULL) when promoting a
  # rehearsal employee to live so agency copies can still reproduce earlier
  # e-signed W-4s whose SSN was later corrected.
  def self.copy_w4_history_for_promotion!(source_employee:, target_employee:)
    Rails.logger.silence do
      source_rows = with_access("agency_copy") do
        where(company_id: source_employee.company_id, employee_id: source_employee.id, tin_type: "ssn", w9_tin_key: nil)
          .order(:recorded_at, :id)
          .to_a
      end
      return 0 if source_rows.empty?

      existing_keys = with_access("agency_copy") do
        where(company_id: target_employee.company_id, employee_id: target_employee.id, tin_type: "ssn", w9_tin_key: nil)
          .pluck(:tin_type, :tin_fingerprint_key_version, :tin_fingerprint)
          .to_set
      end

      rows = source_rows.each_with_object([]) do |row, pending|
        key = [ row.tin_type, row.tin_fingerprint_key_version, row.tin_fingerprint ]
        next if existing_keys.include?(key)

        existing_keys << key
        pending << {
          company_id: target_employee.company_id,
          employee_id: target_employee.id,
          tin_type: row.tin_type,
          tin_fingerprint: row.tin_fingerprint,
          tin_fingerprint_key_version: row.tin_fingerprint_key_version,
          tin_encrypted: row.tin_encrypted,
          recorded_at: row.recorded_at
        }
      end
      return 0 if rows.empty?

      with_access("replace") { insert_all!(rows, returning: false) }
      rows.length
    end
  end

  # Verifies a promoted historical W-4 signature whose SSN was replaced after
  # signing against the employee's copied W-4 tax ID history.
  def self.w4_ssn_matches_history?(employee:, ssn_last4:, fingerprint:, version:)
    return false if employee.blank? || ssn_last4.blank? || fingerprint.blank?

    Rails.logger.silence do
      with_access("agency_copy") do
        where(
          company_id: employee.company_id,
          employee_id: employee.id,
          tin_type: "ssn",
          tin_fingerprint: fingerprint,
          tin_fingerprint_key_version: version,
          w9_tin_key: nil
        ).order(recorded_at: :desc).pluck(:tin_encrypted).any? do |value|
          W4SsnFingerprint.digits(value)&.last(4) == ssn_last4 &&
            W4SsnFingerprint.matches?(value, fingerprint: fingerprint, version: version)
        end
      end
    end
  end

  # Reads every persisted row for encryption readiness under both W-4 and W-9
  # RLS access scopes without exposing values to logs.
  def self.each_for_encryption_readiness(attributes, batch_size: 100, &block)
    Rails.logger.silence do
      with_access("agency_copy") do
        scope = unscoped.select(primary_key, *attributes)
        scope = scope.where(w9_tin_key: nil) if column_names.include?("w9_tin_key")
        scope.find_each(batch_size: batch_size, &block)
      end
      return unless column_names.include?("w9_tin_key")

      with_access("w9_agency_copy") do
        unscoped.where.not(w9_tin_key: nil).select(primary_key, *attributes).find_each(batch_size: batch_size, &block)
      end
    end
  end

  def self.with_access(purpose)
    transaction(requires_new: true) do
      connection = self.connection
      previous = connection.select_value("SELECT current_setting('app.tax_id_history_access', true)")
      connection.execute("SELECT set_config('app.tax_id_history_access', #{connection.quote(purpose)}, true)")
      result = yield
      connection.execute("SELECT set_config('app.tax_id_history_access', #{connection.quote(previous.to_s)}, true)")
      result
    end
  end
  private_class_method :with_access

  # A full (agency or payer) copy: staff with client configuration, or a client
  # manager ClientManagerPolicy allows full copies, never in View As or Sign in
  # as (onboarding spec v5 §4, §5). A client manager also gives a reason, which
  # the audit row keeps; the controller has already required their own fresh
  # second factor.
  def self.full_copy_allowed?(actor, company)
    return false unless Current.view_as_grant.nil? && actor&.payroll_access_allowed? && actor.can_access_company?(company.id)

    StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: company) ||
      ClientManagerPolicy.allowed?(actor, :full_form_copy, company: company)
  end

  FULL_COPY_REASON_MAX = 500

  def self.full_copy_reason!(actor, reason, invalid)
    reason = reason.to_s.strip
    if reason.blank?
      raise invalid, "Give a reason for opening the full copy." if actor.client?

      return nil
    end
    raise invalid, "The reason must be #{FULL_COPY_REASON_MAX} characters or fewer." if reason.length > FULL_COPY_REASON_MAX
    raise invalid, "Remove taxpayer IDs from the reason." if W9Digital.full_tin?(reason)

    begin
      HrTaskEvidence.reject_identifiers!(reason)
    rescue HrTaskWriter::Invalid => error
      raise invalid, error.message
    end
    reason
  end

  def self.with_audited_agency_ssn(request, actor:, reason: nil)
    company = request.company
    raise W4EvidenceCopy::AccessDenied, "Client configuration access required" unless full_copy_allowed?(actor, company)
    reason = full_copy_reason!(actor, reason, W4EvidenceCopy::Invalid)
    raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(company, W4PaperEntryService::KEY)

    signature = request.employee_w4_signature
    raise W4EvidenceCopy::Unavailable, "A signed W-4 is required for an agency copy." unless signature

    transaction do
      AuditLog.record!(user: actor, company_id: company.id, action: "employee_w4#agency_copy",
        record_type: "EmployeeChangeRequest", record_id: request.id, event_category: "compliance",
        metadata: { employee_id: signature.employee_id, signature_id: signature.id, reason: reason }.compact)
      yield ssn_for_agency_copy(signature)
    end
  end

  # W-9 signatures share one protected version for the same worker, TIN type
  # and fingerprint key version. No plaintext read is needed during capture.
  def self.capture_w9_version!(employee, built)
    return if built.formatted_tin.nil?

    payload = built.payload
    version = payload.fetch("tin_fingerprint_key_version")
    fingerprint = payload.fetch("tin_fingerprint")
    key = [ built.tin_type, version, fingerprint ].join(":")
    insert_keyed_version!(
      company_id: employee.company_id, employee_id: employee.id, tin_type: built.tin_type,
      tin_fingerprint: fingerprint, tin_fingerprint_key_version: version, tin_encrypted: built.formatted_tin,
      recorded_at: Time.current, w9_tin_key: key
    )
    key
  end

  CONTRACTOR_TIN_ATTRIBUTES = %w[ssn_encrypted contractor_ein].freeze

  # Contractors sign no W-4, so retain_replaced_ssn! keeps nothing for them.
  # Every SSN, ITIN or EIN a contractor's record replaces is kept here as a
  # keyed version (the same shape a signed W-9 writes) so 1099 filings can be
  # traced to the taxpayer ID on file at the time. Insert only: a version the
  # worker already has is left as it is. Runs inside the employee save, after
  # taking the row lock, so concurrent edits cannot skip the value they replace.
  def self.retain_replaced_contractor_tin!(employee)
    company_id = employee.company_id_in_database
    previous = Employee.where(id: employee.id, company_id: company_id).lock.pick(*CONTRACTOR_TIN_ATTRIBUTES)
    return if previous.nil?

    CONTRACTOR_TIN_ATTRIBUTES.zip(previous).each do |attribute, prior|
      # A column this save doesn't write keeps its stored value, even one a
      # concurrent save just changed, so it was not replaced here.
      next unless employee.will_save_change_to_attribute?(attribute)

      prior_digits = prior.to_s.gsub(/\D/, "")
      next if prior_digits.empty? || prior_digits == employee[attribute].to_s.gsub(/\D/, "")

      unless W9TinFingerprint::NINE_DIGITS.match?(prior_digits)
        Rails.logger.warn("[EmployeeTaxIdHistory] replaced #{attribute} for employee #{employee.id} is not 9 digits; not retained")
        next
      end

      tin_type =
        if attribute == "contractor_ein"
          "ein"
        elsif W9TinFingerprint.itin_digits?(prior_digits)
          "itin"
        else
          "ssn"
        end
      version = W9TinFingerprint::CURRENT_VERSION
      fingerprint = W9TinFingerprint.compute(prior_digits, version: version)
      insert_keyed_version!(
        company_id: company_id, employee_id: employee.id, tin_type: tin_type,
        tin_fingerprint: fingerprint, tin_fingerprint_key_version: version,
        tin_encrypted: W9TinFingerprint.format_tin(tin_type, prior_digits),
        recorded_at: Time.current, w9_tin_key: [ tin_type, version, fingerprint ].join(":")
      )
    end
  end

  # Inserts one keyed (w9_tin_key) version in its own savepoint. A version the
  # worker already has is kept untouched rather than updated.
  def self.insert_keyed_version!(row)
    Rails.logger.silence do
      with_access("w9_capture") { insert_all!([ row ], returning: false) }
    rescue ActiveRecord::RecordNotUnique => error
      raise unless error.cause.respond_to?(:result) &&
        error.cause.result.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) == "idx_w9_tin_version"
    end
  end
  private_class_method :insert_keyed_version!

  def self.with_audited_w9_agency_tin(review, actor:, reason: nil)
    company = review.company
    raise W9EvidenceCopy::AccessDenied, "Client configuration access required" unless full_copy_allowed?(actor, company)
    reason = full_copy_reason!(actor, reason, W9EvidenceCopy::Invalid)
    raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(company, W9Digital::KEY)

    submission = review.submission
    raise W9EvidenceCopy::Unavailable, "Use the employer's signed paper original." if submission.paper_upload?

    transaction do
      audit_w9_read!(review, actor, "agency_copy", reason: reason)
      yield read_w9_tin(submission, purpose: "w9_agency_copy", unavailable: W9EvidenceCopy::Unavailable)
    end
  end

  def self.with_audited_w9_apply_tin(review, actor:)
    raise W9ReviewDecision::AccessDenied, "Client configuration access required" unless review.approvable_by?(actor)
    raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(review.company, W9Digital::KEY)

    transaction do
      audit_w9_read!(review, actor, "apply_tin_read")
      # A TIN that doesn't verify is refused (422); a key that can't be read
      # is "try later" (503), since nothing about the W-9 is wrong.
      yield read_w9_tin(review.submission, purpose: "w9_apply", unavailable: W9ReviewDecision::Invalid,
        key_unavailable: W9ReviewDecision::Unavailable)
    end
  end

  def self.audit_w9_read!(review, actor, action, reason: nil)
    AuditLog.record!(user: actor, company_id: review.company_id, organization_id: review.company.organization_id,
      action: "employee_w9##{action}", record_type: "EmployeeW9Submission", record_id: review.employee_w9_submission_id,
      event_category: "compliance", metadata: { employee_id: review.employee_id, review_request_id: review.id, reason: reason }.compact)
  end
  private_class_method :audit_w9_read!

  def self.read_w9_tin(submission, purpose:, unavailable:, key_unavailable: unavailable)
    return if submission.applied_for?

    Rails.logger.silence do
      with_access(purpose) do
        value = where(company_id: submission.company_id, employee_id: submission.employee_id,
          w9_tin_key: submission.w9_tin_key).pick(:tin_encrypted) if submission.w9_tin_key.present?
        if W9TinFingerprint.matches?(value, fingerprint: submission.tin_fingerprint, version: submission.tin_fingerprint_key_version) &&
            W9TinFingerprint.digits(value)&.last(4) == submission.tin_last4
          value
        else
          raise unavailable, "The original taxpayer ID could not be verified against the signed W-9."
        end
      end
    end
  rescue KeyError
    raise key_unavailable, "Payroll can't check the taxpayer ID right now, so this W-9 can't be used yet. Try again later."
  rescue ActiveRecord::Encryption::Errors::Base
    raise unavailable, "The original taxpayer ID could not be verified against the signed W-9."
  end
  private_class_method :read_w9_tin

  def self.ssn_for_agency_copy(signature)
    version = signature.ssn_fingerprint_key_version
    fingerprint = signature.ssn_fingerprint
    current = signature.employee.reload.ssn_encrypted
    return current if W4SsnFingerprint.matches?(current, fingerprint: fingerprint, version: version)

    Rails.logger.silence do
      with_access("agency_copy") do
        history = where(company_id: signature.company_id, employee_id: signature.employee_id, tin_type: "ssn",
          tin_fingerprint: fingerprint, tin_fingerprint_key_version: version)
        history = history.where(w9_tin_key: nil) if column_names.include?("w9_tin_key")
        history.order(recorded_at: :desc).pluck(:tin_encrypted).find do |value|
            W4SsnFingerprint.matches?(value, fingerprint: fingerprint, version: version)
          end
      end
    end
  end
  private_class_method :ssn_for_agency_copy
end
