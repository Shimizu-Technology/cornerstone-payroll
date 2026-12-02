# frozen_string_literal: true

class EmployeeW9Submission < ApplicationRecord
  self.filter_attributes += [ :tin_encrypted ]

  SOURCES = %w[contractor_esigned paper_upload].freeze
  AUTH_METHODS = %w[invite_email_otp portal_step_up].freeze
  FORBIDDEN_PAYLOAD_KEYS = %w[ssn ssn_encrypted ein itin tin tin_encrypted raw_tin].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :signed_form_upload, class_name: "EmployeeSignedFormUpload", optional: true
  belongs_to :ceremony_version, class_name: "W9CeremonyVersion", optional: true
  belongs_to :invite, class_name: "EmployeeW9Invite", optional: true
  belongs_to :employee_account_link, optional: true
  has_one :review_request, class_name: "EmployeeW9ReviewRequest", foreign_key: :employee_w9_submission_id,
    inverse_of: :submission, dependent: :restrict_with_error

  encrypts :tin_encrypted

  validates :source, inclusion: { in: SOURCES }
  validates :form_revision, :payload, :payload_sha256, :received_on, presence: true
  validates :payload_sha256, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :pdf_sha256, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :session_ref_sha256, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :auth_method, inclusion: { in: AUTH_METHODS }, allow_nil: true
  validate :payload_is_masked_and_canonical
  validate :source_requirements
  validate :same_company_and_contractor

  before_update :prevent_mutation
  before_destroy :prevent_mutation

  scope :recent_first, -> { order(created_at: :desc, id: :desc) }
  # General queries avoid loading tin_encrypted; only audited agency copy reads it.
  scope :without_tin, -> { select(*(column_names - %w[tin_encrypted])) }

  def readonly?
    persisted? || super
  end

  def serializable_hash(options = nil)
    opts = (options || {}).dup
    opts[:except] = Array(opts[:except]) + [ :tin_encrypted, "tin_encrypted" ]
    super(opts)
  end

  def contractor_esigned?
    source == "contractor_esigned"
  end

  def paper_upload?
    source == "paper_upload"
  end

  def tin_type
    payload["tin_type"]
  end

  def tin_last4
    payload["tin_last4"]
  end

  def tin_fingerprint
    payload["tin_fingerprint"]
  end

  def tin_fingerprint_key_version
    payload["tin_fingerprint_key_version"]&.to_i
  end

  def applied_for?
    tin_type == "applied_for"
  end

  def backup_withholding_item2_struck?
    payload["backup_withholding_item2_struck"] == true
  end

  def masked_tin
    W9TinFingerprint.mask_tin(tin_type, tin_last4)
  end

  # Must only be called after authorization and AuditLog.record! (agency copy) or
  # inside Cornerstone review apply! under Rails.logger.silence.
  def read_verified_tin!
    return nil if paper_upload? || applied_for?

    raw_tin = Rails.logger.silence do
      self.class.where(id: id, company_id: company_id).pick(:tin_encrypted)
    end
    return nil if raw_tin.blank?
    return raw_tin if W9TinFingerprint.matches?(raw_tin, fingerprint: tin_fingerprint, version: tin_fingerprint_key_version)

    nil
  end

  private

  def payload_is_masked_and_canonical
    unless payload.is_a?(Hash)
      errors.add(:payload, "must be a JSON object")
      return
    end
    if (payload.keys.map(&:to_s) & FORBIDDEN_PAYLOAD_KEYS).any?
      errors.add(:payload, "must never include a raw or encrypted TIN")
    end
    expected = Digest::SHA256.hexdigest(JSON.generate(QuickbooksHistory::CanonicalJson.normalize(payload)))
    if payload_sha256.present? && payload_sha256 != expected
      errors.add(:payload_sha256, "does not match the canonical payload")
    end
  end

  def source_requirements
    if paper_upload?
      errors.add(:signed_form_upload_id, "is required for a paper W-9 upload") if signed_form_upload_id.blank?
      errors.add(:upload_form_kind, "must be w9") unless upload_form_kind == "w9"
      if signed_form_upload.present?
        unless signed_form_upload.company_id == company_id &&
            signed_form_upload.employee_id == employee_id &&
            signed_form_upload.form_kind == "w9"
          errors.add(:signed_form_upload, "must be a W-9 upload for the same contractor and company")
        end
      end
      return
    end

    errors.add(:ceremony_version, "is required for an e-signed W-9") if ceremony_version_id.blank?
    errors.add(:typed_name, "is required for an e-signed W-9") if typed_name.blank?
    errors.add(:signed_at, "is required for an e-signed W-9") if signed_at.blank?
    errors.add(:pdf_storage_key, "must not be a URL") if pdf_storage_key.to_s.include?("://")
    unless [ invite_id, employee_account_link_id ].compact.one?
      errors.add(:base, "e-signed W-9 must reference either an invite or an employee account link")
    end
    if applied_for?
      errors.add(:tin_encrypted, "must be blank for an Applied For submission") if tin_encrypted.present?
    elsif tin_type.in?(%w[ssn ein itin])
      errors.add(:tin_encrypted, "is required for a complete TIN submission") if tin_encrypted.blank?
    else
      errors.add(:payload, "must include a valid tin_type")
    end
  end

  def same_company_and_contractor
    if employee.present?
      errors.add(:company, "must match the contractor company") unless employee.company_id == company_id
      errors.add(:employee, "must be a 1099 contractor") unless employee.contractor?
    end
    if invite.present? && (invite.company_id != company_id || invite.employee_id != employee_id)
      errors.add(:invite, "must belong to the same contractor and company")
    end
    if employee_account_link.present? && (employee_account_link.company_id != company_id || employee_account_link.employee_id != employee_id)
      errors.add(:employee_account_link, "must belong to the same contractor and company")
    end
  end

  def prevent_mutation
    errors.add(:base, "W-9 evidence is append-only and must be retained")
    throw :abort
  end
end
