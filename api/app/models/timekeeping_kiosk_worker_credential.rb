# frozen_string_literal: true

class TimekeepingKioskWorkerCredential < ApplicationRecord
  STATUSES = %w[active disabled].freeze
  WORKER_CODE_PATTERN = /\A[A-Z0-9][A-Z0-9-]{1,23}\z/

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :configured_by_user, class_name: "User"
  belongs_to :disabled_by_user, class_name: "User", optional: true

  scope :active, -> { where(status: "active") }
  scope :disabled, -> { where(status: "disabled") }

  before_validation :normalize_fields
  before_save :clear_legacy_carry_over_on_new_pin
  # pin_digits describes the PIN-only PIN, so it goes with the lookup digest.
  before_save { self.pin_digits = nil if pin_lookup_digest.nil? }
  after_save :retire_legacy_pin

  validates :status, inclusion: { in: STATUSES }
  validates :worker_code, format: { with: WORKER_CODE_PATTERN }
  validates :pin_verifier, presence: true, length: { in: 32..255 }
  validates :configured_at, presence: true
  validates :failed_attempts, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :pin_digits, inclusion: { in: 4..8 }, allow_nil: true
  validate :tenant_relations_match
  validate :lifecycle_fields_consistent
  validate :self_set_pending_consistent

  def active?
    status == "active"
  end

  def disabled?
    status == "disabled"
  end

  # Has a PIN-only lookup digest: a system PIN, unique in the company.
  def pin_assigned?
    pin_lookup_digest.present?
  end

  def pin_self_set_pending?
    pin_self_set_pending == true
  end

  # The kiosk keypad has digits only (spec 6.3).
  def code_typable?
    worker_code.to_s.match?(/\A\d+\z/)
  end

  def locked?(now = Time.current)
    locked_until.present? && locked_until > now
  end

  private

  # A carried-over AIRE PIN may be 4 to 8 digits (Timekeeping::KioskLegacyPins);
  # any later PIN change is a normal Payroll PIN again.
  def clear_legacy_carry_over_on_new_pin
    return unless will_save_change_to_pin_verifier? && !will_save_change_to_legacy_pin_carried_over?

    self.legacy_pin_carried_over = false
  end

  # Once the worker has a Payroll PIN, their AIRE copy has no use: delete it
  # in the same transaction, whichever path set the PIN.
  def retire_legacy_pin
    return unless active? && pin_lookup_digest.present? && saved_change_to_pin_verifier?

    TimekeepingKioskLegacyPin.where(company_id: company_id, employee_id: employee_id).delete_all
  end

  def normalize_fields
    self.worker_code = worker_code.to_s.strip.upcase
  end

  def tenant_relations_match
    if clock_subject && company_id && (clock_subject.company_id != company_id || clock_subject.employee_id != employee_id)
      errors.add(:clock_subject, "must belong to the same company and employee")
    end
    if employee && company_id && employee.company_id != company_id
      errors.add(:employee, "must belong to the same company")
    end
  end

  def lifecycle_fields_consistent
    if active?
      errors.add(:disabled_at, "must be blank while active") if disabled_at.present?
      errors.add(:disabled_by_user, "must be blank while active") if disabled_by_user_id.present?
    elsif disabled?
      errors.add(:disabled_at, "must be present when disabled") if disabled_at.blank?
      errors.add(:disabled_by_user, "must be present when disabled") if disabled_by_user_id.blank?
    end
  end

  def self_set_pending_consistent
    return unless pin_self_set_pending?

    errors.add(:pin_lookup_digest, "must be blank while awaiting worker PIN setup") if pin_lookup_digest.present?
    errors.add(:pin_lookup_key_version, "must be blank while awaiting worker PIN setup") if pin_lookup_key_version.present?
  end
end
