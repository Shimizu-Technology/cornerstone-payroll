# frozen_string_literal: true

class TimekeepingClockAction < ApplicationRecord
  ACTION_TYPES = %w[clock_in clock_out].freeze
  CAPTURE_CHANNELS = %w[phone].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee, optional: true
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :punch, class_name: "TimekeepingPunch"
  belongs_to :actor_user, class_name: "User"
  belongs_to :employee_account_link, optional: true

  before_validation :assign_employee_from_subject

  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :action_type, inclusion: { in: ACTION_TYPES }
  validates :action_key, presence: true, length: { maximum: 128 }
  validates :request_fingerprint, format: { with: DIGEST_PATTERN }
  validates :response_status, numericality: { only_integer: true, greater_than_or_equal_to: 200, less_than_or_equal_to: 299 }
  validates :employee_account_link, presence: true, if: -> { capture_channel == "phone" }
  validates :employee, presence: true, if: -> { employee_account_link_id.present? }
  validate :tenant_relations_match

  private

  def assign_employee_from_subject
    self.employee_id ||= clock_subject&.employee_id
  end

  def tenant_relations_match
    if clock_subject && company_id && clock_subject.company_id != company_id
      errors.add(:clock_subject, "must belong to the same company")
    end
    if clock_subject && employee_id && clock_subject.employee_id != employee_id
      errors.add(:employee, "must match the clock subject")
    end
    if shift && (shift.company_id != company_id || shift.clock_subject_id != clock_subject_id)
      errors.add(:shift, "must belong to the same company and clock subject")
    end
    if punch && (punch.company_id != company_id || punch.shift_id != shift_id ||
        punch.clock_subject_id != clock_subject_id || punch.punch_type != action_type)
      errors.add(:punch, "must belong to the same company, shift, clock subject, and action type")
    end
    if employee_account_link && company_id
      if employee_account_link.company_id != company_id
        errors.add(:employee_account_link, "must belong to the same company")
      elsif employee_id && employee_account_link.employee_id != employee_id
        errors.add(:employee_account_link, "must belong to the same employee")
      elsif clock_subject&.employee_id && employee_account_link.employee_id != clock_subject.employee_id
        errors.add(:employee_account_link, "must belong to the same employee")
      end
    end
  end
end
