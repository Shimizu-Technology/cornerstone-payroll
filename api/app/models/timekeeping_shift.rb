# frozen_string_literal: true

class TimekeepingShift < ApplicationRecord
  STATUSES = %w[working on_break completed undone withdrawn].freeze
  # Rows that no longer count as time: a kiosk punch undone within its window,
  # or a worker's own pending manual entry they withdrew (AP-6). A withdrawn
  # shift keeps its recorded times for the history, so it is excluded here
  # and from every overlap check rather than collapsed like an undone one.
  UNCOUNTED_STATUSES = %w[undone withdrawn].freeze
  ACTIVE_STATUSES = %w[working on_break].freeze
  ENTRY_SOURCES = %w[phone manual_recovery].freeze

  belongs_to :company
  belongs_to :clock_subject, class_name: "TimekeepingClockSubject"
  belongs_to :module_switch, class_name: "CompanyModuleSwitch"

  has_many :punches, class_name: "TimekeepingPunch", foreign_key: :shift_id, dependent: :restrict_with_error
  has_many :breaks, class_name: "TimekeepingBreak", foreign_key: :shift_id, dependent: :restrict_with_error
  has_many :shift_exceptions, class_name: "TimekeepingShiftException", foreign_key: :shift_id, dependent: :restrict_with_error
  has_many :recovery_events, class_name: "TimekeepingRecoveryEvent", foreign_key: :shift_id, dependent: :restrict_with_error
  has_many :clock_actions, class_name: "TimekeepingClockAction", foreign_key: :shift_id, dependent: :restrict_with_error
  has_many :corrections, class_name: "TimekeepingShiftCorrection", foreign_key: :shift_id, dependent: :restrict_with_error
  has_many :review_decisions, class_name: "TimekeepingShiftReviewDecision", foreign_key: :shift_id, dependent: :restrict_with_error
  has_many :change_requests, class_name: "TimekeepingShiftChangeRequest", foreign_key: :shift_id, dependent: :restrict_with_error
  has_one :work_choice_record, class_name: "TimekeepingWorkChoiceRecord", foreign_key: :shift_id, dependent: :restrict_with_error
  has_one :attendance, class_name: "TimekeepingShiftAttendance", foreign_key: :shift_id, dependent: :restrict_with_error
  has_one :auto_closure, class_name: "TimekeepingShiftAutoClosure", foreign_key: :shift_id, dependent: :restrict_with_error
  has_one :work_attribution, -> { order(:id) }, class_name: "TimekeepingWorkAttribution", foreign_key: :shift_id, dependent: :restrict_with_error
  has_many :work_category_switches, -> { order(:sequence_number) }, class_name: "TimekeepingWorkCategorySwitch", foreign_key: :shift_id,
    dependent: :restrict_with_error

  scope :active, -> { where(status: ACTIVE_STATUSES) }
  scope :not_undone, -> { where.not(status: UNCOUNTED_STATUSES) }
  scope :not_withdrawn, -> { where.not(status: "withdrawn") }
  scope :recent_first, -> { order(clocked_in_at: :desc, id: :desc) }
  scope :overlapping_interval, ->(starts_at, ends_at) do
    not_withdrawn.where("tsrange(clocked_in_at, clocked_out_at, '[)') && tsrange(?, ?, '[)')", starts_at, ends_at)
  end
  scope :with_latest_correction_bounds, -> do
    joins(
      "LEFT JOIN LATERAL (" \
      "  SELECT c.corrected_clocked_in_at, c.corrected_clocked_out_at " \
      "  FROM timekeeping_shift_corrections c " \
      "  WHERE c.company_id = timekeeping_shifts.company_id " \
      "    AND c.shift_id = timekeeping_shifts.id " \
      "  ORDER BY c.revision_number DESC, c.id DESC " \
      "  LIMIT 1" \
      ") latest_corr ON TRUE"
    )
  end
  # Shared effective interval overlap query using PostgreSQL half-open tsrange
  # '[)' semantics (matching the raw DB exclusion constraint): touching edges
  # [a,b) and [b,c) do not overlap, empty intervals [a,a) never overlap, and
  # NULL end bounds represent unbounded active intervals [a, +infinity).
  scope :overlapping_effective_interval, ->(starts_at, ends_at) do
    with_latest_correction_bounds.not_withdrawn.where(
      "tsrange(COALESCE(latest_corr.corrected_clocked_in_at, timekeeping_shifts.clocked_in_at), " \
      "COALESCE(latest_corr.corrected_clocked_out_at, timekeeping_shifts.clocked_out_at), '[)') " \
      "&& tsrange(?, ?, '[)')",
      starts_at,
      ends_at
    )
  end
  # Checks BOTH raw append-only shift intervals (enforced by DB exclusion) AND
  # latest reviewer-corrected effective intervals under the same tsrange '[)'
  # half-open/touching, unbounded-active, and empty-interval semantics.
  scope :overlapping_raw_or_effective_interval, ->(starts_at, ends_at) do
    with_latest_correction_bounds.not_withdrawn.where(
      "(tsrange(timekeeping_shifts.clocked_in_at, timekeeping_shifts.clocked_out_at, '[)') && tsrange(?, ?, '[)')) " \
      "OR (tsrange(COALESCE(latest_corr.corrected_clocked_in_at, timekeeping_shifts.clocked_in_at), " \
      "COALESCE(latest_corr.corrected_clocked_out_at, timekeeping_shifts.clocked_out_at), '[)') && tsrange(?, ?, '[)'))",
      starts_at,
      ends_at,
      starts_at,
      ends_at
    )
  end

  validates :status, inclusion: { in: STATUSES }
  validates :entry_source, inclusion: { in: ENTRY_SOURCES }
  validates :paid_break_seconds, :unpaid_break_seconds, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :timezone, presence: true, length: { maximum: 64 }
  validates :clocked_in_at, :clock_in_work_date, :workweek_started_on, presence: true
  validate :tenant_relations_match
  validate :lifecycle_fields_consistent
  validate :workweek_on_or_before_clock_in_date
  validate :withdrawal_fields_consistent

  def self.rounded_interval_seconds(starts_at, ends_at)
    (ends_at.to_r - starts_at.to_r).round
  end

  def active?
    ACTIVE_STATUSES.include?(status)
  end

  def working?
    status == "working"
  end

  def on_break?
    status == "on_break"
  end

  def completed?
    status == "completed"
  end

  def undone?
    status == "undone"
  end

  def withdrawn?
    status == "withdrawn"
  end

  def crosses_midnight?
    clock_out_work_date.present? && clock_out_work_date > clock_in_work_date
  end

  private

  def tenant_relations_match
    if clock_subject && company_id && clock_subject.company_id != company_id
      errors.add(:clock_subject, "must belong to the same company")
    end
    if module_switch && company_id && module_switch.company_id != company_id
      errors.add(:module_switch, "must belong to the same company")
    end
  end

  def lifecycle_fields_consistent
    if active?
      errors.add(:clocked_out_at, "must be blank while shift is active") if clocked_out_at.present?
      errors.add(:clock_out_work_date, "must be blank while shift is active") if clock_out_work_date.present?
      errors.add(:worked_seconds, "must be blank while shift is active") unless worked_seconds.nil?
      errors.add(:undone_at, "must be blank while shift is active") if undone_at.present?
      errors.add(:undone_action_key, "must be blank while shift is active") if undone_action_key.present?
    elsif completed? || withdrawn?
      errors.add(:clocked_out_at, "must be present when shift is completed") if clocked_out_at.blank?
      errors.add(:clock_out_work_date, "must be present when shift is completed") if clock_out_work_date.blank?
      errors.add(:worked_seconds, "must be present when shift is completed") if worked_seconds.nil?
      errors.add(:undone_at, "must be blank when shift is completed") if undone_at.present?
      errors.add(:undone_action_key, "must be blank when shift is completed") if undone_action_key.present?
      if clocked_in_at && clocked_out_at && clocked_out_at < clocked_in_at
        errors.add(:clocked_out_at, "cannot be earlier than clocked_in_at")
      end
      if clock_in_work_date && clock_out_work_date && clock_out_work_date < clock_in_work_date
        errors.add(:clock_out_work_date, "cannot be earlier than clock_in_work_date")
      end
      if !worked_seconds.nil? && worked_seconds.negative?
        errors.add(:worked_seconds, "must be greater than or equal to 0")
      end
      if worked_seconds && clocked_in_at && clocked_out_at && clocked_out_at >= clocked_in_at &&
          worked_seconds > self.class.rounded_interval_seconds(clocked_in_at, clocked_out_at)
        errors.add(:worked_seconds, "cannot exceed the elapsed shift interval")
      end
    elsif undone?
      errors.add(:clocked_out_at, "must equal clocked_in_at when shift is undone") if clocked_out_at != clocked_in_at
      errors.add(:clock_out_work_date, "must equal clock_in_work_date when shift is undone") if clock_out_work_date != clock_in_work_date
      errors.add(:worked_seconds, "must be 0 when shift is undone") unless worked_seconds == 0
      errors.add(:paid_break_seconds, "must be 0 when shift is undone") unless paid_break_seconds == 0
      errors.add(:unpaid_break_seconds, "must be 0 when shift is undone") unless unpaid_break_seconds == 0
      errors.add(:undone_at, "must be present when shift is undone") if undone_at.blank?
      errors.add(:undone_action_key, "must be present when shift is undone") if undone_action_key.blank?
    end
  end

  def withdrawal_fields_consistent
    if withdrawn?
      errors.add(:withdrawn_at, "must be present when shift is withdrawn") if withdrawn_at.blank?
      errors.add(:entry_source, "must be manual_recovery when shift is withdrawn") unless entry_source == "manual_recovery"
    elsif withdrawn_at.present?
      errors.add(:withdrawn_at, "must be blank unless shift is withdrawn")
    end
  end

  def workweek_on_or_before_clock_in_date
    return unless workweek_started_on && clock_in_work_date && workweek_started_on > clock_in_work_date

    errors.add(:workweek_started_on, "cannot be after clock_in_work_date")
  end
end
