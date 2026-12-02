# frozen_string_literal: true

class EmployeeTaxIdHistory < ApplicationRecord
  self.table_name = "employee_tax_id_history"
  self.filter_attributes += [ :tin_encrypted, :tin_fingerprint ]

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

  def self.with_audited_agency_ssn(request, actor:)
    company = request.company
    unless Current.view_as_grant.nil? && actor&.payroll_access_allowed? && actor.can_access_company?(company.id) &&
        StaffRolePolicy.allowed?(actor, :manage_client_configuration, company: company)
      raise W4EvidenceCopy::AccessDenied, "Client configuration access required"
    end
    raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(company, W4PaperEntryService::KEY)

    signature = request.employee_w4_signature
    raise W4EvidenceCopy::Unavailable, "A signed W-4 is required for an agency copy." unless signature

    transaction do
      AuditLog.record!(user: actor, company_id: company.id, action: "employee_w4#agency_copy",
        record_type: "EmployeeChangeRequest", record_id: request.id, event_category: "compliance",
        metadata: { employee_id: signature.employee_id, signature_id: signature.id })
      yield ssn_for_agency_copy(signature)
    end
  end

  def self.ssn_for_agency_copy(signature)
    version = signature.ssn_fingerprint_key_version
    fingerprint = signature.ssn_fingerprint
    current = signature.employee.reload.ssn_encrypted
    return current if W4SsnFingerprint.matches?(current, fingerprint: fingerprint, version: version)

    Rails.logger.silence do
      with_access("agency_copy") do
        where(company_id: signature.company_id, employee_id: signature.employee_id, tin_type: "ssn",
          tin_fingerprint: fingerprint, tin_fingerprint_key_version: version)
          .order(recorded_at: :desc).pluck(:tin_encrypted).find do |value|
            W4SsnFingerprint.matches?(value, fingerprint: fingerprint, version: version)
          end
      end
    end
  end
  private_class_method :ssn_for_agency_copy
end
