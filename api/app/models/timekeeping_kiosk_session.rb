# frozen_string_literal: true

class TimekeepingKioskSession < ApplicationRecord
  STATUSES = %w[active ended expired revoked].freeze
  # Extend moves expires_at forward, never past this from sign-in (spec 7.1).
  MAX_LIFETIME = 15.minutes
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/
  # A retry may still deliver the worker's one action this long after sign-in
  # (spec 8.10), never past the device's expiry.
  COMMIT_GRANT_TTL = 20.minutes
  COMMIT_GRANT_REVOKE_REASONS = %w[credential_updated credential_disabled pin_reset device_revoked].freeze
  # A session closed this way can still deliver its grant's one action; a
  # revoked session never can (spec 8.10, check 3).
  GRANT_DELIVERABLE_ENDED_REASONS = %w[worker_done superseded_by_next_worker replaced_for_new_shift].freeze

  belongs_to :company
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice"
  belongs_to :site, class_name: "TimekeepingSite"
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"

  has_many :punches, class_name: "TimekeepingPunch", foreign_key: :kiosk_session_id, dependent: :restrict_with_error
  has_many :clock_actions, class_name: "TimekeepingClockAction", foreign_key: :kiosk_session_id, dependent: :restrict_with_error
  has_many :action_intents, class_name: "TimekeepingKioskActionIntent", foreign_key: :kiosk_session_id,
    dependent: :restrict_with_error

  scope :active, -> { where(status: "active") }

  validates :status, inclusion: { in: STATUSES }
  validates :started_at, :expires_at, presence: true
  validates :session_token_digest, format: { with: DIGEST_PATTERN }, allow_nil: true
  validates :ended_reason, length: { maximum: 64 }, allow_nil: true
  validates :commit_grant_digest, format: { with: DIGEST_PATTERN }, allow_nil: true
  validates :commit_grant_revoked_reason, inclusion: { in: COMMIT_GRANT_REVOKE_REASONS }, allow_nil: true
  validate :tenant_relations_match
  validate :lifecycle_fields_consistent

  def active?
    status == "active"
  end

  def expired?(now = Time.current)
    expires_at.present? && expires_at <= now
  end

  def usable?(now = Time.current)
    active? && !expired?(now)
  end

  def commit_grant_live?(now = Time.current)
    commit_grant_expires_at.present? && now < commit_grant_expires_at && commit_grant_revoked_at.nil?
  end

  private

  def tenant_relations_match
    if kiosk_device && company_id && (kiosk_device.company_id != company_id || kiosk_device.site_id != site_id)
      errors.add(:kiosk_device, "must belong to the same company and site")
    end
    if clock_subject && company_id && (clock_subject.company_id != company_id || clock_subject.employee_id != employee_id)
      errors.add(:clock_subject, "must belong to the same company and employee")
    end
    if module_switch && company_id && module_switch.company_id != company_id
      errors.add(:module_switch, "must belong to the same company")
    end
  end

  def lifecycle_fields_consistent
    if started_at && expires_at && expires_at <= started_at
      errors.add(:expires_at, "must be after started_at")
    end
    if started_at && expires_at && expires_at > started_at + MAX_LIFETIME
      errors.add(:expires_at, "must be within 15 minutes of started_at")
    end

    if active?
      errors.add(:session_token_digest, "must be present while active") if session_token_digest.blank?
      errors.add(:ended_at, "must be blank while active") if ended_at.present?
    else
      errors.add(:session_token_digest, "must be blank when closed") if session_token_digest.present?
      errors.add(:ended_at, "must be present when closed") if ended_at.blank?
    end
  end
end
