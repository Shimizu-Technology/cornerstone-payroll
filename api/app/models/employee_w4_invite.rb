# frozen_string_literal: true

# A W-2 employee's one-time emailed W-4 link (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md).
# The token, link session, code and verified session are kept only as digests.
class EmployeeW4Invite < ApplicationRecord
  include EmailedFormLink

  LINK_RULES = W4LinkRules
  self.filter_attributes += [ :token_digest, :otp_digest, :otp_session_digest, :exchange_session_digest ]

  STATUSES = EmailedFormLink::STATUSES
  DELIVERY_STATUSES = EmailedFormLink::DELIVERY_STATUSES
  ACCESS_EVENT_TYPES = %w[invite_sent link_opened otp_sent otp_verified signed recipient_reported].freeze
  REVOKE_REASONS = %w[
    reissued cancelled email_changed signed_elsewhere paper_received deactivated terminated reclassified
    recipient_reported app_route
  ].freeze

  belongs_to :company
  belongs_to :employee
  belongs_to :invited_by, class_name: "User"
  belongs_to :revoked_by, class_name: "User", optional: true
  has_one :signature, class_name: "EmployeeW4Signature", foreign_key: :employee_w4_invite_id, inverse_of: :employee_w4_invite,
    dependent: :restrict_with_error

  validates :recipient_email, :token_digest, :expires_at, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :delivery_status, inclusion: { in: DELIVERY_STATUSES }
  validates :token_digest, uniqueness: true, format: { with: EmailedFormLink::DIGEST }
  validates :otp_digest, format: { with: EmailedFormLink::DIGEST }, allow_nil: true
  validates :otp_session_digest, uniqueness: true, format: { with: EmailedFormLink::DIGEST }, allow_nil: true
  validates :exchange_session_digest, uniqueness: true, format: { with: EmailedFormLink::DIGEST }, allow_nil: true
  validates :revoke_reason, inclusion: { in: REVOKE_REASONS }, allow_nil: true
  validates :revoke_reason, presence: true, if: -> { status == "revoked" }
  validates :otp_attempts, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: W4LinkRules::OTP_MAX_ATTEMPTS }
  validate :company_matches_employee
  validate :employee_must_be_w2, on: :create

  def self.otp_key_credential = :W4_LINK_OTP_HMAC_KEY
  def self.otp_key_purpose = "w4-link-otp-v1"

  def unavailable_error
    W4LinkService.unavailable
  end

  private

  def company_matches_employee
    return if company_id.blank? || employee.blank? || company_id == employee.company_id

    errors.add(:company, "must match the employee's company")
  end

  def employee_must_be_w2
    return if employee.blank? || employee.w2_employee?

    errors.add(:employee, "must be a W-2 employee")
  end
end
