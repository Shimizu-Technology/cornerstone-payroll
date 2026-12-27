# frozen_string_literal: true

class TimekeepingShiftException < ApplicationRecord
  # Review exceptions record what happened for a manager to check (p1.08 B3,
  # spec 8.1 M7): a break over its limit, a forgotten clock-out, a late delivery.
  REVIEW_TYPES = %w[long_break_review stale_shift_review late_delivery_review].freeze
  KIOSK_ONLY_REVIEW_TYPES = %w[stale_shift_review late_delivery_review].freeze
  REVIEW_ACTION_KINDS = %w[clock_in clock_out break_start break_end break_end_clock_out].freeze
  # A worker's "I worked during lunch" report (W-B safety valve, 29 CFR
  # 785.19), from the phone or the kiosk, one per break. Append-only: the
  # supervisor resolves it with a shift correction that marks the lunch paid.
  MEAL_INTERRUPTION_REPORT = "meal_interruption_report"
  KIOSK_TYPES = (REVIEW_TYPES + [ MEAL_INTERRUPTION_REPORT ]).freeze
  EXCEPTION_TYPES = (%w[meal_waiver split_shift_emergency] + REVIEW_TYPES + [ MEAL_INTERRUPTION_REPORT ]).freeze
  AUTHORITY_KINDS = %w[worker_report employer_attestation].freeze
  # "system": the 12-hour automatic close, for a long_break_review only, with
  # no person, link, kiosk device or session (timekeeping_shift_exceptions_system_check).
  SYSTEM_CHANNEL = "system"
  CAPTURE_CHANNELS = %w[phone manual_recovery employer_review kiosk system].freeze
  POSITIVE_ID = /\A[1-9][0-9]*\z/

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee, optional: true
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :related_shift, class_name: "TimekeepingShift", optional: true
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :actor_user, class_name: "User", optional: true
  belongs_to :employee_account_link, optional: true
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice", optional: true
  belongs_to :kiosk_session, class_name: "TimekeepingKioskSession", optional: true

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
  validates :actor_user, presence: true, unless: -> { capture_channel == "kiosk" || system? }
  validates :kiosk_device, :kiosk_session, presence: true, if: -> { capture_channel == "kiosk" }
  validates :employee, presence: true, if: -> { employee_account_link_id.present? }
  validate :authority_and_exception_requirements_met
  validate :tenant_relations_match
  validate :workweek_on_or_before_work_date

  def worker_report?
    authority_kind == "worker_report"
  end

  def review?
    REVIEW_TYPES.include?(exception_type)
  end

  def system?
    capture_channel == SYSTEM_CHANNEL
  end

  def self.kiosk_label(device)
    "Kiosk (#{device&.name.presence || 'Time clock'})"
  end

  # Who recorded the row, for readers (kiosk spec 8.14): a kiosk row has no
  # actor user and reads as its tablet. Preload :kiosk_device and :actor_user.
  def actor_label
    return self.class.kiosk_label(kiosk_device) if capture_channel == "kiosk"
    return "System" if system?

    actor_user&.name.presence || actor_user&.email.presence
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
      unless %w[phone manual_recovery kiosk system].include?(capture_channel)
        errors.add(:capture_channel, "must be phone, manual_recovery, kiosk or system for a worker report")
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

    if capture_channel == "kiosk"
      errors.add(:exception_type, "must be a review exception at the kiosk") unless KIOSK_TYPES.include?(exception_type)
      errors.add(:actor_user, "must be blank for kiosk exceptions") if actor_user_id.present?
      errors.add(:employee_account_link, "must be blank for kiosk exceptions") if employee_account_link_id.present?
    else
      errors.add(:kiosk_device, "must be blank for non-kiosk exceptions") if kiosk_device_id.present?
      errors.add(:kiosk_session, "must be blank for non-kiosk exceptions") if kiosk_session_id.present?
    end

    system_requirements_met if system?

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
    review_requirements_met if review?
    meal_interruption_requirements_met if exception_type == MEAL_INTERRUPTION_REPORT
  end

  # Mirrors timekeeping_shift_exceptions_meal_report_check.
  def meal_interruption_requirements_met
    errors.add(:authority_kind, "must be worker_report for a lunch report") unless worker_report?
    errors.add(:capture_channel, "must be phone or kiosk for a lunch report") unless %w[phone kiosk].include?(capture_channel)
    errors.add(:employee, "must be present for a lunch report") if employee_id.blank?
    errors.add(:related_shift, "must be blank for a lunch report") if related_shift_id.present?
    %i[worker_consented employer_consented extraordinary_emergency].each do |flag|
      errors.add(flag, "must be false for a lunch report") if public_send(:"#{flag}?")
    end
    data = metadata.is_a?(Hash) ? metadata : {}
    errors.add(:metadata, "must name the break for a lunch report") unless data["break_id"].to_s.match?(POSITIVE_ID)
  end

  # Mirrors timekeeping_shift_exceptions_system_check: only the automatic
  # close's long-break review, and nobody on record.
  def system_requirements_met
    errors.add(:exception_type, "must be long_break_review for a system exception") unless exception_type == "long_break_review"
    errors.add(:actor_user, "must be blank for a system exception") if actor_user_id.present?
    errors.add(:employee_account_link, "must be blank for a system exception") if employee_account_link_id.present?
  end

  # A review exception is never a consent or an emergency: one worker, one shift.
  def review_requirements_met
    errors.add(:authority_kind, "must be worker_report for a review exception") unless worker_report?
    errors.add(:employee, "must be present for a review exception") if employee_id.blank?
    errors.add(:related_shift, "must be blank for a review exception") if related_shift_id.present?
    %i[worker_consented employer_consented extraordinary_emergency].each do |flag|
      errors.add(flag, "must be false for a review exception") if public_send(:"#{flag}?")
    end
    data = metadata.is_a?(Hash) ? metadata : {}
    break_id = data["break_id"].to_s
    if exception_type == "long_break_review" && !break_id.match?(POSITIVE_ID)
      errors.add(:metadata, "must name the break for a long-break review")
    end
    return unless KIOSK_ONLY_REVIEW_TYPES.include?(exception_type)

    errors.add(:capture_channel, "must be kiosk for this review exception") unless capture_channel == "kiosk"
    action_kind = data["action_kind"].to_s
    if !REVIEW_ACTION_KINDS.include?(action_kind)
      errors.add(:metadata, "must name the action for this review exception")
    elsif action_kind.start_with?("break_") && !break_id.match?(POSITIVE_ID)
      errors.add(:metadata, "must name the break for a break action")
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
