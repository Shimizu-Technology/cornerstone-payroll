# frozen_string_literal: true

class EmployeeW4Signature < ApplicationRecord
  self.filter_attributes += [ :payload, :typed_name, :visited_steps, :ip_address, :user_agent ]

  ZIP_CODE = /\A\d{5}(?:-\d{4})?\z/
  HEX_DIGEST = /\A[0-9a-f]{64}\z/
  SIGNER_FIELDS = %w[first_name middle_initial last_name address_line1 address_line2 city state zip].freeze
  PAYLOAD_FIELDS = (
    SIGNER_FIELDS + %w[ssn_last4 ssn_fingerprint ssn_fingerprint_key_version step3_children_credit step3_other_dependents_credit
      filing_status w4_step2_multiple_jobs w4_dependent_credit w4_step4a_other_income w4_step4b_deductions
      additional_withholding withholding_exempt exempt_tax_year nonresident_alien nra_notation]
  ).freeze

  MONEY_FIELDS = %w[
    step3_children_credit step3_other_dependents_credit w4_dependent_credit w4_step4a_other_income w4_step4b_deductions additional_withholding
  ].freeze
  BOOLEAN_FIELDS = %w[withholding_exempt nonresident_alien w4_step2_multiple_jobs nra_notation].freeze

  SIGNING_MODES = %w[self_service assisted_in_person].freeze
  # email_code: self-service on an emailed W-4 link (EmployeeW4Invite), where
  # second_factor_verified_at is when the emailed code was verified.
  AUTH_LEVELS = %w[second_factor assisted_in_person_id_check email_code].freeze

  # Set only when promoting a historical rehearsal signature whose employee SSN
  # was subsequently corrected and preserved in employee_tax_id_history.
  attr_accessor :allow_historical_ssn_match

  belongs_to :company
  belongs_to :employee
  belongs_to :user, optional: true
  belongs_to :employee_account_link, optional: true
  belongs_to :employee_w4_invite, optional: true, inverse_of: :signature
  belongs_to :ceremony_version, class_name: "W4CeremonyVersion"
  belongs_to :assisted_session, class_name: "EmployeeW4AssistedSession", optional: true
  belongs_to :assisted_by_user, class_name: "User", optional: true

  before_validation :set_digests, on: :create
  validates :signing_mode, inclusion: { in: SIGNING_MODES }
  validates :form_template_sha256, :ceremony_digest, :payload_sha256, :session_ref_sha256, :pdf_sha256,
    format: { with: HEX_DIGEST }
  validates :typed_name, :signed_at, :received_on, :ip_address, :visited_steps,
    :pdf_storage_key, :renderer_version, presence: true
  validates :auth_level, inclusion: { in: AUTH_LEVELS }
  validates :ssn_matched_record, inclusion: { in: [ true ] }
  validate :masked_payload
  validate :has_valid_form_entries
  validate :matches_signer_and_ceremony
  validate :matches_edition_and_authentication

  def readonly?
    persisted? || super
  end

  def self_service?
    signing_mode == "self_service"
  end

  def assisted_in_person?
    signing_mode == "assisted_in_person"
  end

  def emailed_link?
    self_service? && auth_level == "email_code"
  end

  def ssn_last4 = payload.fetch("ssn_last4")
  def ssn_fingerprint = payload.fetch("ssn_fingerprint")
  def ssn_fingerprint_key_version = Integer(payload.fetch("ssn_fingerprint_key_version"))

  def election_attributes
    payload.slice(*PAYLOAD_FIELDS.intersection(
      (EmployeeW4Election::PROFILE_ATTRIBUTES + EmployeeW4Election::ELECTION_ONLY_ATTRIBUTES).map(&:to_s)
    )).merge(
      "w4_form_version" => form_year, "w4_signed_on" => received_on.iso8601, "received_on" => received_on.iso8601,
      "receipt_method" => assisted_in_person? ? "assisted_esign" : "employee_esign",
      "allowances" => 0, "w4_source_reference" => nil
    )
  end

  def self.canonical_payload(payload)
    values = payload.as_json
    MONEY_FIELDS.each do |field|
      amount = payload[field]
      values[field] = amount.to_s("F") if amount.is_a?(BigDecimal)
    end
    values.sort.to_h
  end

  def self.digest_for(canonical_payload)
    Digest::SHA256.hexdigest(JSON.generate(canonical_payload))
  end

  # Slice 4a records who and what proved the signer at insert (onboarding spec
  # v5 §6.4). Until it ships no signed form carries that evidence, so a client
  # manager can't approve one and staff review it (spec v5 §12, test 19).
  def signer_evidence_recorded?
    false
  end

  private

  def set_digests
    if payload.is_a?(Hash)
      self.payload = self.class.canonical_payload(payload)
      self.payload_sha256 = self.class.digest_for(payload)
    end
    self.ceremony_digest = ceremony_version&.digest
  end

  def masked_payload
    valid_shape = payload.is_a?(Hash) && (payload.keys - PAYLOAD_FIELDS).empty? &&
      payload.values.all? { |value| value.nil? || value.is_a?(String) || value.is_a?(Numeric) || value == true || value == false }
    unless valid_shape && payload["ssn_last4"].to_s.match?(/\A[0-9]{4}\z/) &&
        payload["ssn_fingerprint"].to_s.match?(HEX_DIGEST) && Integer(payload["ssn_fingerprint_key_version"], exception: false).to_i.positive?
      errors.add(:payload, "must contain form entries and only a masked SSN")
      return
    end

    signed_identity = payload.slice(*SIGNER_FIELDS)
    if ZIP_CODE.match?(signed_identity["zip"].to_s) &&
        W4SsnFingerprint.digits(signed_identity["zip"]) != W4SsnFingerprint.digits(employee&.ssn_encrypted)
      signed_identity.delete("zip")
    end
    (signed_identity.values + [ typed_name ]).each { |value| HrTaskEvidence.reject_identifiers!(value.to_s) }
  rescue HrTaskWriter::Invalid
    errors.add(:payload, "must not contain a full SSN")
  end

  def has_valid_form_entries
    return unless payload.is_a?(Hash) && employee

    values = payload.slice(*SIGNER_FIELDS)
    if values.values.any? { |value| !value.nil? && !value.is_a?(String) } ||
        values.values_at("first_name", "last_name").any?(&:blank?)
      errors.add(:payload, "must include the signer's name and textual address fields")
    end
    booleans = BOOLEAN_FIELDS
    booleans -= %w[w4_step2_multiple_jobs nra_notation] if payload["withholding_exempt"] == true
    if booleans.any? { |field| payload.key?(field) && ![ true, false ].include?(payload[field]) } ||
        MONEY_FIELDS.any? { |field| payload[field].present? && !payload[field].to_s.match?(/\A[0-9]+(?:\.[0-9]{1,2})?\z/) }
      errors.add(:payload, "contains an invalid checkbox or dollar amount")
    end
    ssn_version = Integer(payload["ssn_fingerprint_key_version"], exception: false) || W4SsnFingerprint::CURRENT_VERSION
    matches_current = payload["ssn_last4"] == employee.ssn_last_four &&
      W4SsnFingerprint.matches?(employee.ssn_encrypted, fingerprint: payload["ssn_fingerprint"].to_s, version: ssn_version)
    matches_history = !matches_current && allow_historical_ssn_match == true &&
      EmployeeTaxIdHistory.w4_ssn_matches_history?(
        employee: employee,
        ssn_last4: payload["ssn_last4"],
        fingerprint: payload["ssn_fingerprint"].to_s,
        version: ssn_version
      )
    unless matches_current || matches_history
      errors.add(:payload, "must match the signer's verified SSN")
    end
  end

  def matches_signer_and_ceremony
    if emailed_link?
      if employee_account_link_id.present? || user_id.present?
        errors.add(:signing_mode, "cannot include an employee account link or signer user on an emailed-link signature")
      end
      unless employee_w4_invite && employee_w4_invite.employee_id == employee_id && employee_w4_invite.company_id == company_id
        errors.add(:employee_w4_invite, "must match the worker")
      end
      if assisted_fields_present?
        errors.add(:signing_mode, "cannot include assisted signing fields on an emailed-link signature")
      end
    elsif self_service?
      unless employee_account_link && employee_account_link.employee_id == employee_id &&
          employee_account_link.company_id == company_id && employee_account_link.user_id == user_id
        errors.add(:employee_account_link, "must match the worker and signer")
      end
      errors.add(:employee_w4_invite, "must be blank for an app signature") if employee_w4_invite_id.present?
      if assisted_fields_present?
        errors.add(:signing_mode, "cannot include assisted signing fields on a self-service signature")
      end
    elsif assisted_in_person?
      errors.add(:employee_w4_invite, "must be blank for an assisted signature") if employee_w4_invite_id.present?
      if employee_account_link_id.present? || user_id.present?
        errors.add(:signing_mode, "cannot include an employee account link or signer user on an assisted signature")
      end
      unless assisted_session && assisted_session.company_id == company_id && assisted_session.employee_id == employee_id
        errors.add(:assisted_session, "must match the worker and company")
      else
        unless assisted_session.status == "completed" && assisted_session.end_reason == "signed"
          errors.add(:assisted_session, "must be a completed signed session")
        end
        unless assisted_session.form_year == form_year &&
            assisted_session.assisted_by_user_id == assisted_by_user_id &&
            assisted_session.assisted_by_role == assisted_by_role &&
            assisted_session.assisted_id_type == assisted_id_type &&
            same_microsecond?(assisted_session.assisted_id_attested_at, assisted_id_attested_at) &&
            same_microsecond?(assisted_session.handoff_locked_at, assisted_handoff_at) &&
            assisted_session.reviewed_payload_sha256.present? &&
            assisted_session.reviewed_payload_sha256 == payload_sha256 &&
            assisted_session.session_token_digest.present? &&
            assisted_session.session_token_digest == session_ref_sha256
          errors.add(:assisted_session, "must match the signature's facilitator, handoff, and reviewed payload evidence")
        end
      end
      unless assisted_by_user_id.present? && assisted_by_role.in?(EmployeeW4AssistedSession::ROLES) &&
          EmployeeW4AssistedSession::ID_TYPES.key?(assisted_id_type.to_s) &&
          assisted_id_attested_at.present? && assisted_handoff_at.present?
        errors.add(:assisted_session, "must record the facilitator, ID type, attestation, and handoff timestamps")
      end
    end
    errors.add(:ceremony_version, "must belong to the worker's company") unless ceremony_version&.company_id == company_id
    if ceremony_version && ceremony_version.ceremony_kind != signing_mode
      errors.add(:ceremony_version, "must match the signing mode")
    end
  end

  # Mirrors w4_signature_auth_check's ASSISTED_BLANK.
  def assisted_fields_present?
    [ assisted_session_id, assisted_by_user_id, assisted_by_role, assisted_id_type, assisted_id_attested_at, assisted_handoff_at ].any?(&:present?)
  end

  def matches_edition_and_authentication
    edition = W4FormEdition.for(form_year)
    errors.add(:form_template_sha256, "must match the form edition") unless edition&.template_sha256 == form_template_sha256
    if signed_at && received_on != signed_at.in_time_zone("Guam").to_date
      errors.add(:received_on, "must be the Guam signing date")
    end
    if emailed_link?
      if second_factor_verified_at.blank?
        errors.add(:second_factor_verified_at, "can't be blank")
      elsif signed_at && !second_factor_verified_at.between?(signed_at - W4LinkRules::SESSION_LIFETIME, signed_at)
        errors.add(:second_factor_verified_at, "must be within the emailed link's signing session")
      end
    elsif self_service?
      errors.add(:auth_level, "must be second_factor for self-service signing") unless auth_level == "second_factor"
      if second_factor_verified_at.blank?
        errors.add(:second_factor_verified_at, "can't be blank")
      elsif signed_at && !second_factor_verified_at.between?(signed_at - 10.minutes, signed_at)
        errors.add(:second_factor_verified_at, "must be within ten minutes before signing")
      end
    elsif assisted_in_person?
      errors.add(:auth_level, "must be assisted_in_person_id_check for assisted signing") unless auth_level == "assisted_in_person_id_check"
      errors.add(:second_factor_verified_at, "must be blank for assisted signing") if second_factor_verified_at.present?
      if assisted_id_attested_at && assisted_handoff_at && assisted_id_attested_at > assisted_handoff_at
        errors.add(:assisted_id_attested_at, "must be on or before handoff")
      end
      if assisted_handoff_at && signed_at && assisted_handoff_at > signed_at
        errors.add(:assisted_handoff_at, "must be on or before signing")
      end
    end
  end

  def same_microsecond?(left, right)
    return false unless left && right

    left.change(nsec: (left.nsec / 1000) * 1000) == right.change(nsec: (right.nsec / 1000) * 1000)
  end
end
