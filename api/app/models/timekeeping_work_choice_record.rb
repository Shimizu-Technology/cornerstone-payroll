# frozen_string_literal: true

class TimekeepingWorkChoiceRecord < ApplicationRecord
  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :punch, class_name: "TimekeepingPunch"
  belongs_to :worker_assignment, class_name: "TimekeepingWorkerAssignment"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :site, class_name: "TimekeepingSite"
  belongs_to :work_category, class_name: "TimekeepingWorkCategory"
  belongs_to :schedule, class_name: "TimekeepingSchedule", optional: true
  belongs_to :review_group, class_name: "TimekeepingReviewGroup", optional: true
  belongs_to :actor_user, class_name: "User", optional: true
  belongs_to :employee_account_link, optional: true
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice", optional: true
  belongs_to :kiosk_session, class_name: "TimekeepingKioskSession", optional: true

  scope :recent_first, -> { order(recorded_at: :desc, id: :desc) }

  validates :punch_type, inclusion: { in: %w[clock_in] }
  validates :capture_channel, inclusion: { in: %w[phone kiosk manual_recovery] }
  validates :actor_user, :employee_account_link, presence: true, if: -> { capture_channel == "phone" }
  validates :actor_user, presence: true, if: -> { capture_channel == "manual_recovery" }
  validates :kiosk_device, :kiosk_session, presence: true, if: -> { capture_channel == "kiosk" }
  validates :client_action_key, presence: true, length: { maximum: 128 }
  validates :assignment_version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :site_name_snapshot, :work_category_name_snapshot, :recorded_at, :work_date, :timezone, presence: true
  validates :note, length: { maximum: 240 }, allow_nil: true
  validate :channel_actor_fields_consistent
  validate :tenant_relations_match

  private

  def channel_actor_fields_consistent
    if capture_channel.in?(%w[phone manual_recovery])
      errors.add(:kiosk_device, "must be blank for #{capture_channel.humanize(capitalize: false)} records") if kiosk_device_id.present?
      errors.add(:kiosk_session, "must be blank for #{capture_channel.humanize(capitalize: false)} records") if kiosk_session_id.present?
    elsif capture_channel == "kiosk"
      errors.add(:actor_user, "must be blank for kiosk records") if actor_user_id.present?
      errors.add(:employee_account_link, "must be blank for kiosk records") if employee_account_link_id.present?
    end
  end

  def tenant_relations_match
    if clock_subject && company_id && (clock_subject.company_id != company_id || clock_subject.employee_id != employee_id)
      errors.add(:clock_subject, "must belong to the same company and employee")
    end
    if shift && (shift.company_id != company_id || shift.clock_subject_id != clock_subject_id)
      errors.add(:shift, "must belong to the same company and clock subject")
    end
    if punch && (punch.company_id != company_id || punch.clock_subject_id != clock_subject_id || punch.shift_id != shift_id || punch.punch_type != punch_type || punch.client_action_key != client_action_key)
      errors.add(:punch, "must match the same company, subject, shift, punch type, and action key")
    end
    # The database's punch foreign keys hold these too; checked here so a
    # mismatch is a validation error, not a constraint failure.
    if punch && (punch.capture_channel != capture_channel || punch.actor_user_id != actor_user_id ||
        punch.employee_account_link_id != employee_account_link_id)
      errors.add(:punch, "must match the same capture channel, actor, and account link")
    end
    if worker_assignment && company_id && (worker_assignment.company_id != company_id || worker_assignment.clock_subject_id != clock_subject_id || (assignment_version && worker_assignment.version != assignment_version))
      errors.add(:worker_assignment, "must match the same company, clock subject, and assignment version")
    end
    if site && company_id && site.company_id != company_id
      errors.add(:site, "must belong to the same company")
    end
    if work_category && company_id && work_category.company_id != company_id
      errors.add(:work_category, "must belong to the same company")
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
  end
end
