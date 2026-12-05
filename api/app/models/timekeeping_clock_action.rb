# frozen_string_literal: true

class TimekeepingClockAction < ApplicationRecord
  ACTION_TYPES = %w[clock_in clock_out].freeze
  CAPTURE_CHANNELS = %w[phone].freeze
  DIGEST_PATTERN = /\A[0-9a-f]{64}\z/

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :punch, class_name: "TimekeepingPunch"
  belongs_to :actor_user, class_name: "User"
  belongs_to :employee_account_link, optional: true

  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :action_type, inclusion: { in: ACTION_TYPES }
  validates :action_key, presence: true, length: { maximum: 128 }
  validates :request_fingerprint, format: { with: DIGEST_PATTERN }
  validates :response_status, numericality: { only_integer: true, greater_than_or_equal_to: 200, less_than_or_equal_to: 299 }
  validates :employee_account_link, presence: true, if: -> { capture_channel == "phone" }
  validate :tenant_relations_match

  private

  def tenant_relations_match
    if clock_subject && company_id && clock_subject.company_id != company_id
      errors.add(:clock_subject, "must belong to the same company")
    end
    if shift && (shift.company_id != company_id || shift.clock_subject_id != clock_subject_id)
      errors.add(:shift, "must belong to the same company and clock subject")
    end
    if punch && (punch.company_id != company_id || punch.shift_id != shift_id || punch.clock_subject_id != clock_subject_id)
      errors.add(:punch, "must belong to the same company, shift, and clock subject")
    end
    if employee_account_link && company_id && employee_account_link.company_id != company_id
      errors.add(:employee_account_link, "must belong to the same company")
    end
  end
end
