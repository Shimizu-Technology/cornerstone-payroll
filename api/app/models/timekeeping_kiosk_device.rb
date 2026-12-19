# frozen_string_literal: true

class TimekeepingKioskDevice < ApplicationRecord
  STATUSES = %w[pending_pairing paired revoked].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :site, class_name: "TimekeepingSite"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :created_by_user, class_name: "User"
  belongs_to :revoked_by_user, class_name: "User", optional: true

  has_many :sessions, class_name: "TimekeepingKioskSession", foreign_key: :kiosk_device_id, dependent: :restrict_with_error
  has_many :punches, class_name: "TimekeepingPunch", foreign_key: :kiosk_device_id, dependent: :restrict_with_error
  has_many :clock_actions, class_name: "TimekeepingClockAction", foreign_key: :kiosk_device_id, dependent: :restrict_with_error
  has_many :lock_events, class_name: "TimekeepingKioskLockEvent", foreign_key: :kiosk_device_id, dependent: :restrict_with_error

  scope :paired, -> { where(status: "paired") }
  scope :pending_pairing, -> { where(status: "pending_pairing") }
  scope :revoked, -> { where(status: "revoked") }
  scope :ordered, -> { order(Arel.sql("CASE status WHEN 'paired' THEN 0 WHEN 'pending_pairing' THEN 1 ELSE 2 END, lower(name) ASC, id ASC")) }

  before_validation :normalize_fields

  validates :name, presence: true, length: { maximum: 120 }
  validates :status, inclusion: { in: STATUSES }
  validates :failed_pin_attempts, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :consecutive_pin_failures, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :pairing_code_digest, format: { with: DIGEST_PATTERN }, allow_nil: true
  validates :device_token_digest, format: { with: DIGEST_PATTERN }, allow_nil: true
  validates :revocation_reason, length: { maximum: 240 }, allow_nil: true
  validate :tenant_relations_match
  validate :lifecycle_fields_consistent

  def pending_pairing?
    status == "pending_pairing"
  end

  def paired?
    status == "paired"
  end

  def revoked?
    status == "revoked"
  end

  def pairing_expired?(now = Time.current)
    pending_pairing? && pairing_expires_at.present? && pairing_expires_at <= now
  end

  def expired?(now = Time.current)
    paired? && expires_at.present? && expires_at <= now
  end

  def usable?(now = Time.current)
    paired? && !expired?(now)
  end

  def pin_locked?(now = Time.current)
    pin_locked_until.present? && pin_locked_until > now
  end

  private

  def normalize_fields
    self.name = name.to_s.strip
    self.revocation_reason = revocation_reason.is_a?(String) ? revocation_reason.strip.presence : nil
  end

  def tenant_relations_match
    if site && company_id && site.company_id != company_id
      errors.add(:site, "must belong to the same company")
    end
    if module_switch && company_id && module_switch.company_id != company_id
      errors.add(:module_switch, "must belong to the same company")
    end
  end

  def lifecycle_fields_consistent
    case status
    when "pending_pairing"
      errors.add(:pairing_code_digest, "must be present while pending pairing") if pairing_code_digest.blank?
      errors.add(:pairing_expires_at, "must be present while pending pairing") if pairing_expires_at.blank?
      errors.add(:device_token_digest, "must be blank while pending pairing") if device_token_digest.present?
      errors.add(:paired_at, "must be blank while pending pairing") if paired_at.present?
      errors.add(:expires_at, "must be blank while pending pairing") if expires_at.present?
      errors.add(:revoked_at, "must be blank while pending pairing") if revoked_at.present?
      errors.add(:revoked_by_user, "must be blank while pending pairing") if revoked_by_user_id.present?
    when "paired"
      errors.add(:pairing_code_digest, "must be blank when paired") if pairing_code_digest.present?
      errors.add(:device_token_digest, "must be present when paired") if device_token_digest.blank?
      errors.add(:paired_at, "must be present when paired") if paired_at.blank?
      errors.add(:expires_at, "must be present when paired") if expires_at.blank?
      if paired_at && expires_at && expires_at <= paired_at
        errors.add(:expires_at, "must be after paired_at")
      end
      errors.add(:revoked_at, "must be blank when paired") if revoked_at.present?
      errors.add(:revoked_by_user, "must be blank when paired") if revoked_by_user_id.present?
    when "revoked"
      errors.add(:pairing_code_digest, "must be blank when revoked") if pairing_code_digest.present?
      errors.add(:device_token_digest, "must be blank when revoked") if device_token_digest.present?
      errors.add(:revoked_at, "must be present when revoked") if revoked_at.blank?
      errors.add(:revoked_by_user, "must be present when revoked") if revoked_by_user_id.blank?
    end
  end
end
