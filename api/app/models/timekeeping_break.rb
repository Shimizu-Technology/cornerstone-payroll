# frozen_string_literal: true

class TimekeepingBreak < ApplicationRecord
  BREAK_TYPES = %w[paid_rest unpaid_meal on_duty_meal].freeze
  CAPTURE_CHANNELS = %w[phone manual_recovery kiosk].freeze
  STATUSES = %w[active completed undone].freeze
  # The meal minimum a new break records at start. Every completed lunch
  # (unpaid_meal) the worker was relieved for is unpaid, whatever its length
  # (company decision, Dec 26, 2026; it applies to every client). A break
  # recorded earlier keeps the minimum it recorded (1800 before that day), so
  # its pay never changes. Lunches past the long-lunch limit stay paid until a
  # manager reviews them (LongBreakRule).
  UNPAID_MEAL_MINIMUM_SECONDS = 0

  # Start-time snapshots: what the break was started as never changes.
  attr_readonly :minimum_unpaid_meal_seconds, :company_break_type_id, :break_type_label

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :employee, optional: true
  belongs_to :shift, class_name: "TimekeepingShift"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"
  belongs_to :actor_user, class_name: "User", optional: true
  belongs_to :employee_account_link, optional: true
  belongs_to :kiosk_device, class_name: "TimekeepingKioskDevice", optional: true
  belongs_to :kiosk_session, class_name: "TimekeepingKioskSession", optional: true
  belongs_to :company_break_type, class_name: "TimekeepingBreakType", optional: true

  scope :active, -> { where(status: "active") }
  scope :completed, -> { where(status: "completed") }
  scope :not_undone, -> { where.not(status: "undone") }
  scope :chronological, -> { order(:started_at, :id) }
  scope :overlapping_interval, ->(starts_at, ends_at) do
    where("tsrange(started_at, ended_at, '[)') && tsrange(?, ?, '[)')", starts_at, ends_at)
  end

  before_validation :assign_employee_from_subject

  validates :minimum_unpaid_meal_seconds, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :break_type, inclusion: { in: BREAK_TYPES }
  validates :capture_channel, inclusion: { in: CAPTURE_CHANNELS }
  validates :end_capture_channel, inclusion: { in: CAPTURE_CHANNELS }, allow_nil: true
  validates :status, inclusion: { in: STATUSES }
  validates :started_at, :start_work_date, :workweek_started_on, :timezone, :start_action_key, presence: true
  validates :timezone, length: { maximum: 64 }
  validates :start_action_key, length: { maximum: 128 }
  validates :end_action_key, length: { maximum: 128 }, allow_nil: true
  validates :notes, length: { maximum: 500 }, allow_nil: true
  validates :break_type_label, length: { maximum: 80 }, allow_nil: true
  validates :break_type_label, presence: true, if: -> { company_break_type_id.present? }
  validates :employee_account_link, presence: true, if: -> { capture_channel == "phone" }
  validates :actor_user, presence: true, unless: -> { capture_channel == "kiosk" }
  validates :kiosk_device, :kiosk_session, :employee, presence: true, if: -> { capture_channel == "kiosk" }
  validates :employee, presence: true, if: -> { employee_account_link_id.present? }
  validate :channel_actor_fields_consistent
  validate :tenant_relations_match
  validate :lifecycle_fields_consistent
  validate :compensation_fields_consistent
  validate :workweek_on_or_before_start_work_date

  # Exact unrounded interval in whole seconds (floor) so a 29:59.5 meal never rounds up to 30:00.
  def self.actual_interval_seconds(starts_at, ends_at)
    (ends_at.to_r - starts_at.to_r).floor
  end

  # The one rule that decides whether a break is paid; every write path (phone, kiosk,
  # staff-assisted entry, recovery, shift closure, earlier clock-out, history conversion)
  # calls it, and timekeeping_breaks_compensation_check enforces the same formula.
  # A completed unpaid_meal is unpaid when the worker was fully relieved and it lasted at
  # least the minimum it recorded at start (0 for breaks recorded from Dec 26, 2026, so any
  # length). Unknown (nil) or not-relieved (false) relief, a rest break and an on-duty meal
  # are compensable (paid: true, qualifying_unpaid_meal: false).
  def self.evaluate_compensation(break_type:, started_at:, ended_at:, fully_relieved:, minimum_unpaid_meal_seconds:)
    actual_elapsed = ended_at.to_r - started_at.to_r
    duration_seconds = actual_elapsed.floor
    normalized_relieved = case break_type
    when "on_duty_meal"
      false
    when "paid_rest"
      nil
    else
      fully_relieved.nil? ? nil : (fully_relieved == true)
    end

    qualifying = break_type == "unpaid_meal" &&
      normalized_relieved == true &&
      actual_elapsed >= minimum_unpaid_meal_seconds.to_i

    {
      duration_seconds: duration_seconds,
      fully_relieved: normalized_relieved,
      qualifying_unpaid_meal: qualifying,
      paid: !qualifying
    }
  end

  def active?
    status == "active"
  end

  def completed?
    status == "completed"
  end

  def undone?
    status == "undone"
  end

  def paid_rest?
    break_type == "paid_rest"
  end

  def unpaid_meal?
    break_type == "unpaid_meal"
  end

  def on_duty_meal?
    break_type == "on_duty_meal"
  end

  private

  def assign_employee_from_subject
    self.employee_id ||= clock_subject&.employee_id
  end

  def channel_actor_fields_consistent
    if capture_channel == "kiosk"
      errors.add(:actor_user, "must be blank for kiosk breaks") if actor_user_id.present?
      errors.add(:employee_account_link, "must be blank for kiosk breaks") if employee_account_link_id.present?
    else
      errors.add(:kiosk_device, "must be blank for non-kiosk breaks") if kiosk_device_id.present?
      errors.add(:kiosk_session, "must be blank for non-kiosk breaks") if kiosk_session_id.present?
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
    if company_break_type && company_id && company_break_type.company_id != company_id
      errors.add(:company_break_type, "must belong to the same company")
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

  def lifecycle_fields_consistent
    if active?
      errors.add(:ended_at, "must be blank while break is active") if ended_at.present?
      errors.add(:end_work_date, "must be blank while break is active") if end_work_date.present?
      errors.add(:duration_seconds, "must be blank while break is active") unless duration_seconds.nil?
      errors.add(:end_action_key, "must be blank while break is active") if end_action_key.present?
      errors.add(:end_capture_channel, "must be blank while break is active") if end_capture_channel.present?
      errors.add(:paid, "must be true while a meal is in progress") if unpaid_meal? && !paid?
      errors.add(:qualifying_unpaid_meal, "must be false while break is active") if qualifying_unpaid_meal?
      errors.add(:fully_relieved, "cannot be true while break is active") if fully_relieved == true
      errors.add(:undone_at, "must be blank while break is active") if undone_at.present?
      errors.add(:undone_action_key, "must be blank while break is active") if undone_action_key.present?
    elsif completed?
      errors.add(:ended_at, "must be present when break is completed") if ended_at.blank?
      errors.add(:end_work_date, "must be present when break is completed") if end_work_date.blank?
      errors.add(:duration_seconds, "must be present when break is completed") if duration_seconds.nil?
      errors.add(:end_action_key, "must be present when break is completed") if end_action_key.blank?
      errors.add(:undone_at, "must be blank when break is completed") if undone_at.present?
      errors.add(:undone_action_key, "must be blank when break is completed") if undone_action_key.present?
      if started_at && ended_at && ended_at < started_at
        errors.add(:ended_at, "cannot be earlier than started_at")
      end
      if start_work_date && end_work_date && end_work_date < start_work_date
        errors.add(:end_work_date, "cannot be earlier than start_work_date")
      end
      if !duration_seconds.nil? && duration_seconds.negative?
        errors.add(:duration_seconds, "must be greater than or equal to 0")
      end
      if duration_seconds && started_at && ended_at && ended_at >= started_at &&
          duration_seconds != self.class.actual_interval_seconds(started_at, ended_at)
        errors.add(:duration_seconds, "must match the exact unrounded elapsed break interval in whole seconds")
      end
    elsif undone?
      errors.add(:ended_at, "must equal started_at when break is undone") if ended_at != started_at
      errors.add(:end_work_date, "must equal start_work_date when break is undone") if end_work_date != start_work_date
      errors.add(:duration_seconds, "must be 0 when break is undone") unless duration_seconds == 0
      errors.add(:end_action_key, "must be blank when break is undone") if end_action_key.present?
      errors.add(:end_capture_channel, "must be blank when break is undone") if end_capture_channel.present?
      errors.add(:paid, "must be false when break is undone") if paid?
      errors.add(:qualifying_unpaid_meal, "must be false when break is undone") if qualifying_unpaid_meal?
      errors.add(:fully_relieved, "must be blank when break is undone") unless fully_relieved.nil?
      errors.add(:undone_at, "must be present when break is undone") if undone_at.blank?
      errors.add(:undone_action_key, "must be present when break is undone") if undone_action_key.blank?
    end
  end

  def compensation_fields_consistent
    return if undone?

    if paid_rest? || on_duty_meal?
      errors.add(:paid, "must be true for paid rest and on-duty meal breaks") unless paid?
      errors.add(:qualifying_unpaid_meal, "must be false for paid rest and on-duty meal breaks") if qualifying_unpaid_meal?
      errors.add(:fully_relieved, "cannot be true for an on-duty meal") if on_duty_meal? && fully_relieved == true
    elsif unpaid_meal? && completed? && started_at && ended_at && ended_at >= started_at
      expected = self.class.evaluate_compensation(
        break_type: break_type,
        started_at: started_at,
        ended_at: ended_at,
        minimum_unpaid_meal_seconds: minimum_unpaid_meal_seconds,
        fully_relieved: fully_relieved
      )
      if qualifying_unpaid_meal? != expected[:qualifying_unpaid_meal]
        errors.add(:qualifying_unpaid_meal, "requires full relief from duty for at least the recorded meal minimum")
      end
      if paid? != expected[:paid]
        errors.add(:paid, "must be false for qualifying unpaid meals and true for compensable meals")
      end
    end
  end

  def workweek_on_or_before_start_work_date
    return unless workweek_started_on && start_work_date && workweek_started_on > start_work_date

    errors.add(:workweek_started_on, "cannot be after start_work_date")
  end
end
