# frozen_string_literal: true

class TimekeepingShiftException < ApplicationRecord
  EXCEPTION_TYPES = %w[meal_waiver split_shift_emergency].freeze
  AUTHORITY_KINDS = %w[worker_report employer_attestation].freeze
  CAPTURE_CHANNELS = %w[phone manual_recovery employer_review].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee, optional: true
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :related_shift, class_name: "TimekeepingShift", optional: true
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :actor_user, class_name: "User"
  belongs_to :employee_account_link, optional: true

  before_validation :assign_employee_from_subject

  validates :exception_type, inclusion: { in: EXCEPTION_TYPES }
  validates :authority_kind, inclusion: { in: AUTHORITY_KINDS }
  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :recorded_at, :work_date, :workweek_started_on, :timezone, :reason, :evidence_summary,
    :client_action_key, presence: true
  validates :timezone, length: { maximum: 64 }
  validates :reason, :evidence_summary, length: { maximum: 1000 }
  validates :client_action_key, length: { maximum: 128 }
  validates :employee_account_link, presence: true, if: -> { capture_channel == "phone" }
  validates :employee, presence: true, if: -> { employee_account_link_id.present? }
  validate :authority_and_exception_requirements_met
  validate :tenant_relations_match
  validate :workweek_on_or_before_work_date

  def worker_report?
    authority_kind == "worker_report"
  end

  def employer_attestation?
    authority_kind == "employer_attestation"
  end

  private

  def assign_employee_from_subject
    self.employee_id ||= clock_subject&.employee_id
  end

  def authority_and_exception_requirements_met
    if worker_report?
      unless %w[phone manual_recovery].include?(capture_channel)
        errors.add(:capture_channel, "must be phone or manual_recovery for a worker report")
      end
      if employer_consented?
        errors.add(:employer_consented, "cannot be set by a worker report without employer attestation")
      end
    elsif employer_attestation?
      unless capture_channel == "employer_review"
        errors.add(:capture_channel, "must be employer_review for an employer attestation")
      end
      if employee_account_link_id.present?
        errors.add(:employee_account_link, "must be blank for an employer attestation")
      end
    end

    case exception_type
    when "meal_waiver"
      errors.add(:related_shift, "must be blank for a meal waiver") if related_shift_id.present?
      if worker_report? && !worker_consented?
        errors.add(:worker_consented, "must be true for a worker meal waiver report")
      elsif employer_attestation? && !employer_consented?
        errors.add(:employer_consented, "must be true for an employer meal waiver attestation")
      end
    when "split_shift_emergency"
      unless extraordinary_emergency?
        errors.add(:extraordinary_emergency, "must be true for a split-shift exception")
      end
      if related_shift_id.blank?
        errors.add(:related_shift, "must reference the qualifying paired shift")
      elsif related_shift_id == shift_id
        errors.add(:related_shift, "cannot reference the same shift")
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
    if related_shift && (related_shift.company_id != company_id || related_shift.clock_subject_id != clock_subject_id)
      errors.add(:related_shift, "must belong to the same company and clock subject")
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
