# frozen_string_literal: true

class EmployeeW4AssistedSession < ApplicationRecord
  self.filter_attributes += [ :manager_clerk_session_id, :device_ip_address, :device_user_agent, :visited_steps, :ssn_last4, :ssn_fingerprint ]

  encrypts :manager_clerk_session_id

  ID_TYPES = {
    "guam_driver_license" => "Guam Driver's License",
    "guam_id" => "Guam Identification Card",
    "us_passport" => "U.S. Passport",
    "passport_card" => "U.S. Passport Card",
    "military_id" => "U.S. Military ID",
    "permanent_resident_card" => "Permanent Resident Card (Green Card)",
    "employment_authorization_card" => "Employment Authorization Document (EAD)",
    "compact_passport_fsm_rmi_palau" => "FSM, RMI, or Palau Compact Passport",
    "other_government_photo_id" => "Other Government-Issued Photo ID"
  }.freeze

  ROLES = %w[client_manager cornerstone_staff].freeze
  AUTH_LEVELS = %w[second_factor first_factor].freeze
  STATUSES = %w[pending_handoff active completed cancelled expired replaced].freeze
  OPEN_STATUSES = %w[pending_handoff active].freeze
  TERMINAL_STATUSES = %w[completed cancelled expired replaced].freeze
  END_REASONS = %w[
    signed
    cancelled
    signout_failed
    facilitator_session_not_revoked
    handoff_unacknowledged
    idle_timeout
    hard_timeout
    grant_expired
    replaced
  ].freeze

  LAUNCH_GRANT_TTL = 2.minutes
  ACK_TTL = 90.seconds
  IDLE_TTL = 15.minutes
  HARD_TTL = 30.minutes
  TOKEN_PATTERN = /\A[A-Za-z0-9_-]{43}\z/
  HEX_DIGEST = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :employee
  belongs_to :assisted_by_user, class_name: "User"
  has_one :employee_w4_signature, foreign_key: :assisted_session_id, dependent: :restrict_with_error

  scope :open_sessions, -> { where(status: OPEN_STATUSES) }

  validates :form_kind, inclusion: { in: [ "w4" ] }
  validates :form_year, numericality: { only_integer: true, greater_than_or_equal_to: 2020 }
  validates :assisted_by_role, inclusion: { in: ROLES }
  validates :assisted_id_type, inclusion: { in: ID_TYPES.keys }
  validates :manager_auth_level, inclusion: { in: AUTH_LEVELS }
  validates :status, inclusion: { in: STATUSES }
  validates :end_reason, inclusion: { in: END_REASONS }, allow_nil: true
  validates :launch_grant_digest, :manager_session_ref_sha256, format: { with: HEX_DIGEST }
  validates :session_token_digest, :reviewed_payload_sha256, format: { with: HEX_DIGEST }, allow_nil: true
  validates :launch_grant_expires_at, :assisted_id_attested_at, :manager_step_up_at,
    :device_ip_address, :started_at, :expires_at, presence: true
  validate :same_company_employee

  def self.digest_token(token)
    return nil unless token.is_a?(String) && TOKEN_PATTERN.match?(token)

    Digest::SHA256.hexdigest(token)
  end

  def self.id_type_label(type)
    ID_TYPES.fetch(type.to_s, type.to_s.humanize)
  end

  def open?
    OPEN_STATUSES.include?(status)
  end

  def terminal?
    TERMINAL_STATUSES.include?(status)
  end

  def pending_handoff?
    status == "pending_handoff"
  end

  def active?
    status == "active"
  end

  def grant_expired?(now: Time.current)
    launch_grant_expires_at <= now || expires_at <= now
  end

  def ack_expires_at
    return nil unless handoff_locked_at.present?

    [ handoff_locked_at + ACK_TTL, expires_at ].min
  end

  def acknowledged?
    acknowledged_at.present?
  end

  def ack_expired?(now: Time.current)
    active? && acknowledged_at.nil? && ack_expires_at.present? && ack_expires_at <= now
  end

  def idle_expired?(now: Time.current)
    idle_expires_at.present? && idle_expires_at <= now
  end

  def hard_expired?(now: Time.current)
    expires_at <= now
  end

  private

  def same_company_employee
    return if employee.blank? || employee.company_id == company_id

    errors.add(:employee, "must belong to the session company")
  end
end
