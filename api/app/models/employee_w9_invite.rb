# frozen_string_literal: true

class EmployeeW9Invite < ApplicationRecord
  include EmailedFormLink

  LINK_RULES = W9Digital
  self.filter_attributes += [ :token_digest, :otp_digest, :otp_session_digest, :exchange_session_digest ]

  STATUSES = EmailedFormLink::STATUSES
  DELIVERY_STATUSES = EmailedFormLink::DELIVERY_STATUSES
  PROVIDER_DELIVERY_STATUSES = EmailedFormLink::PROVIDER_DELIVERY_STATUSES
  FINAL_DELIVERY_STATUSES = EmailedFormLink::FINAL_DELIVERY_STATUSES
  SOFT_BOUNCES = EmailedFormLink::SOFT_BOUNCES
  ACCESS_EVENT_TYPES = %w[invite_sent link_opened otp_sent otp_verified step_viewed signed recipient_reported].freeze
  REVOKE_REASONS = %w[
    reissued cancelled email_changed signed_elsewhere paper_received
    deactivated terminated reclassified recipient_reported
  ].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :invited_by, class_name: "User"
  belongs_to :email_binding_confirmed_by, class_name: "User"
  belongs_to :revoked_by, class_name: "User", optional: true
  has_one :submission, class_name: "EmployeeW9Submission", foreign_key: :invite_id, inverse_of: :invite, dependent: :restrict_with_error

  validates :recipient_email, :email_binding_confirmed_at, :token_digest, :expires_at, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :delivery_status, inclusion: { in: DELIVERY_STATUSES }
  validates :token_digest, uniqueness: true, format: { with: /\A[0-9a-f]{64}\z/ }
  validates :otp_digest, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :otp_session_digest, uniqueness: true, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :exchange_session_digest, uniqueness: true, format: { with: /\A[0-9a-f]{64}\z/ }, allow_nil: true
  validates :revoke_reason, inclusion: { in: REVOKE_REASONS }, allow_nil: true
  validates :revoke_reason, presence: true, if: -> { status == "revoked" }
  validates :otp_attempts, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: W9Digital::OTP_MAX_ATTEMPTS }
  validate :company_matches_employee
  validate :employee_must_be_contractor

  def self.otp_key_credential = :W9_OTP_HMAC_KEY
  def self.otp_key_purpose = "w9-invite-otp-v1"

  def unavailable_error
    W9InviteService.unavailable
  end

  private

  def company_matches_employee
    return if company_id.blank? || employee.blank? || company_id == employee.company_id

    errors.add(:company, "must match the contractor company")
  end

  def employee_must_be_contractor
    return if employee.blank? || employee.contractor?

    errors.add(:employee, "must be a 1099 contractor")
  end
end
