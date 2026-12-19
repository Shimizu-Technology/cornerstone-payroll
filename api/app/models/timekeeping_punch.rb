# frozen_string_literal: true

class TimekeepingPunch < ApplicationRecord
  PUNCH_TYPES = %w[clock_in clock_out].freeze
  CAPTURE_CHANNELS = %w[phone manual_recovery kiosk].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee, optional: true
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :actor_user, class_name: "User", optional: true
  belongs_to :employee_account_link, optional: true
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice", optional: true
  belongs_to :kiosk_session, class_name: "TimekeepingKioskSession", optional: true

  scope :not_undone, -> { where(undone_at: nil) }

  before_validation :assign_employee_from_subject

  validates :punch_type, inclusion: { in: PUNCH_TYPES }
  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :occurred_at, :work_date, :workweek_started_on, :timezone, :client_action_key, presence: true
  validates :timezone, length: { maximum: 64 }
  validates :client_action_key, length: { maximum: 128 }
  validates :actor_user, :employee_account_link, presence: true, if: -> { capture_channel == "phone" }
  validates :actor_user, presence: true, if: -> { capture_channel == "manual_recovery" }
  validates :kiosk_device, :kiosk_session, :employee, presence: true, if: -> { capture_channel == "kiosk" }
  validates :employee, presence: true, if: -> { employee_account_link_id.present? }
  validate :channel_actor_fields_consistent
  validate :tenant_relations_match
  validate :workweek_on_or_before_work_date

  def undone?
    undone_at.present?
  end

  private

  def assign_employee_from_subject
    self.employee_id ||= clock_subject&.employee_id
  end

  def channel_actor_fields_consistent
    if capture_channel == "kiosk"
      errors.add(:actor_user, "must be blank for kiosk punches") if actor_user_id.present?
      errors.add(:employee_account_link, "must be blank for kiosk punches") if employee_account_link_id.present?
    else
      errors.add(:kiosk_device, "must be blank for non-kiosk punches") if kiosk_device_id.present?
      errors.add(:kiosk_session, "must be blank for non-kiosk punches") if kiosk_session_id.present?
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
    if kiosk_device && company_id && kiosk_device.company_id != company_id
      errors.add(:kiosk_device, "must belong to the same company")
    end
    if kiosk_session && company_id
      if kiosk_session.company_id != company_id ||
          (kiosk_device_id && kiosk_session.kiosk_device_id != kiosk_device_id) ||
          (clock_subject_id && kiosk_session.clock_subject_id != clock_subject_id)
        errors.add(:kiosk_session, "must match company, kiosk device, and clock subject")
      end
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
