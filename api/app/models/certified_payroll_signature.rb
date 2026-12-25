# frozen_string_literal: true

# The certifying official's signature on one weekly certified payroll
# report's Statement of Compliance (docs/certified-payroll/BUILD_PLAN.md
# CP-1.7, SPEC.md §4.4 item 13, §6 item 2), on the EmployeeW4Signature
# pattern: the ceremony text's version and digest, the signed payload's
# SHA-256, the stored document's SHA-256, the Clerk session's SHA-256 and a
# second factor verified just before signing.
#
# electronic: signed in the app; the stored document is the WH-347 stamped
# with the signer and verification footer. wet: signed in ink on the DRAFT
# download; the stored document is the uploaded scan.
#
# Written only by CertifiedPayroll::SigningCeremony. Never changed or removed
# (readonly here, CertifiedPayrollSignatureGuards in the database).
class CertifiedPayrollSignature < ApplicationRecord
  self.filter_attributes += [ :payload, :signer_typed_name, :signer_phone, :signer_email, :ip_address, :user_agent ]

  HEX_DIGEST = /\A[0-9a-f]{64}\z/
  SIGNING_METHODS = %w[electronic wet].freeze
  AUTH_LEVELS = %w[second_factor].freeze
  WET_CONTENT_TYPES = %w[application/pdf image/png image/jpeg].freeze

  belongs_to :company
  belongs_to :report, class_name: "CertifiedPayrollReport", foreign_key: :certified_payroll_report_id, inverse_of: :signature
  belongs_to :certifying_official, class_name: "CertifiedPayrollCertifyingOfficial"
  belongs_to :signer, class_name: "User", foreign_key: :signer_user_id

  validates :signing_method, inclusion: { in: SIGNING_METHODS }
  validates :auth_level, inclusion: { in: AUTH_LEVELS }
  validates :ceremony_digest, :payload_sha256, :snapshot_sha256, :session_ref_sha256, :pdf_sha256, :form_template_sha256,
    format: { with: HEX_DIGEST }
  validates :ceremony_version, :form_version, :renderer_version, :pdf_storage_key, :signed_at, :second_factor_verified_at,
    :ip_address, presence: true
  validates :signer_typed_name, :signer_title, presence: true, length: { maximum: 120 }
  validates :box5_confirmed, inclusion: { in: [ true ] }
  validates :pdf_byte_size, numericality: { only_integer: true, greater_than: 0 }
  validate :matches_report_and_official
  validate :second_factor_fresh_at_signing
  validate :boxes_shape
  validate :document_type

  def readonly?
    persisted? || super
  end

  def electronic?
    signing_method == "electronic"
  end

  def wet?
    signing_method == "wet"
  end

  # The short reference the verification footer prints.
  def short_digest
    payload_sha256.to_s.first(12)
  end

  def self.canonical_payload(payload)
    deep_sort(payload.as_json)
  end

  def self.digest_for(canonical_payload)
    Digest::SHA256.hexdigest(JSON.generate(canonical_payload))
  end

  def self.deep_sort(value)
    case value
    when Hash then value.keys.sort.to_h { |key| [ key, deep_sort(value[key]) ] }
    when Array then value.map { |item| deep_sort(item) }
    else value
    end
  end

  private

  # The second factor was verified within the step-up window before signing (the DB checks the same).
  def second_factor_fresh_at_signing
    return if second_factor_verified_at.blank? || signed_at.blank?
    return if second_factor_verified_at.between?(signed_at - MfaPolicy::STEP_UP_MAX_AGE_MINUTES.minutes, signed_at)

    errors.add(:second_factor_verified_at, "must be within #{MfaPolicy::STEP_UP_MAX_AGE_MINUTES} minutes before signing")
  end

  def matches_report_and_official
    if report && (report.company_id != company_id || report.snapshot_sha256 != snapshot_sha256)
      errors.add(:report, "must be this company's report, signed for its current snapshot")
    end
    return unless certifying_official

    unless certifying_official.company_id == company_id && certifying_official.user_id == signer_user_id && certifying_official.active?
      errors.add(:certifying_official, "must be the signer's active designation for this company")
    end
  end

  def boxes_shape
    boxes = statement_boxes
    unless boxes.is_a?(Array) && boxes.length == 6 && boxes.all? { |box| box == true || box == false } &&
        boxes.values_at(0, 1, 2, 5).all? && boxes[4] == box5_fringe_benefits
      errors.add(:statement_boxes, "must hold the six Statement of Compliance boxes, with 1, 2, 3 and 6 checked")
    end
    if payload.is_a?(Hash)
      errors.add(:payload_sha256, "must be the payload's digest") unless self.class.digest_for(self.class.canonical_payload(payload)) == payload_sha256
    else
      errors.add(:payload, "must be an object")
    end
  end

  def document_type
    allowed = electronic? ? %w[application/pdf] : WET_CONTENT_TYPES
    errors.add(:pdf_content_type, "isn't allowed for a #{signing_method} signature") unless allowed.include?(pdf_content_type)
    errors.add(:pdf_storage_key, "must be a private object key, never a URL") if pdf_storage_key.to_s.include?("://")
  end
end
