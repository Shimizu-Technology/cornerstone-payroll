# frozen_string_literal: true

class TimekeepingShiftException < ApplicationRecord
  EXCEPTION_TYPES = %w[meal_waiver split_shift_emergency].freeze
  CAPTURE_CHANNELS = %w[phone manual_recovery].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee, optional: true
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :actor_user, class_name: "User"
  belongs_to :employee_account_link, optional: true

  before_validation :assign_employee_from_subject

  validates :exception_type, inclusion: { in: EXCEPTION_TYPES }
  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :recorded_at, :work_date, :workweek_started_on, :timezone, :reason, :evidence_summary,
    :client_action_key, presence: true
  validates :timezone, length: { maximum: 64 }
  validates :reason, :evidence_summary, length: { maximum: 1000 }
  validates :client_action_key, length: { maximum: 128 }
  validates :employee_account_link, presence: true, if: -> { capture_channel == "phone" }
  validates :employee, presence: true, if: -> { employee_account_link_id.present? }
  validate :exception_requirements_met
  validate :tenant_relations_match
  validate :workweek_on_or_before_work_date

  private

  def assign_employee_from_subject
    self.employee_id ||= clock_subject&.employee_id
  end

  def exception_requirements_met
    case exception_type
    when "meal_waiver"
      unless worker_consented? && employer_consented?
        errors.add(:base, "Mutual meal waiver requires both worker and employer consent")
      end
    when "split_shift_emergency"
      unless extraordinary_emergency?
        errors.add(:extraordinary_emergency, "must be true for a split-shift exception")
      end
    end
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
    if module_switch && company_id && module_switch.company_id != company_id
      errors.add(:module_switch, "must belong to the same company")
    end
    if employee_account_link && company_id
      if employee_account_link.company_id != company_id
        errors.add(:employee_account_link, "must belong to the same company")
      elsif employee_id && employee_account_link.employee_id != employee_id
        errors.add(:employee_account_link, "must belong to the same employee")
      elsif clock_subject&.employee_id && employee_account_link.employee_id != clock_subject.employee_id
        errors.add(:employee_account_link, "must belong to the same employee")
      elsif actor_user_id && employee_account_link.user_id != actor_user_id
        errors.add(:employee_account_link, "must belong to the actor user")
      end
    end
  end

  def workweek_on_or_before_work_date
    return unless workweek_started_on && work_date && workweek_started_on > work_date

    errors.add(:workweek_started_on, "cannot be after work_date")
  end
end
