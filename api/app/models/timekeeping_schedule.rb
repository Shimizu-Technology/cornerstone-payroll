# frozen_string_literal: true

class TimekeepingSchedule < ApplicationRecord
  STATUSES = %w[active archived].freeze
  VALID_WEEKDAYS = (0..6).to_a.freeze

  belongs_to :company
  belongs_to :created_by_user, class_name: "User"
  belongs_to :archived_by_user, class_name: "User", optional: true

  has_many :worker_assignments, class_name: "TimekeepingWorkerAssignment", foreign_key: :schedule_id, dependent: :restrict_with_error
  has_many :work_choice_records, class_name: "TimekeepingWorkChoiceRecord", foreign_key: :schedule_id, dependent: :restrict_with_error

  scope :active, -> { where(status: "active") }
  scope :archived, -> { where(status: "archived") }
  scope :ordered, -> { order(Arel.sql("CASE WHEN status = 'active' THEN 0 ELSE 1 END, lower(name) ASC, id ASC")) }

  before_validation :normalize_fields

  validates :name, presence: true, length: { maximum: 120 }
  validates :timezone, presence: true, length: { maximum: 64 }
  validates :start_time_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than: 1440 }
  validates :end_time_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than: 1440 }
  validates :early_clock_in_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 120 }
  validates :status, inclusion: { in: STATUSES }
  validate :valid_timezone
  validate :valid_workdays
  validate :valid_time_window
  validate :archival_fields_consistent

  def active?
    status == "active"
  end

  def archived?
    status == "archived"
  end

  private

  def normalize_fields
    self.name = name.to_s.strip
    self.timezone = timezone.to_s.strip.presence || PayrollBusinessClock::TIME_ZONE
    if workdays.is_a?(Array)
      self.workdays = workdays.map { |d| d.is_a?(Integer) ? d : Integer(d, 10) }.uniq.sort
    end
  rescue ArgumentError, TypeError
    # Leave invalid workdays intact so validation reports the error cleanly.
  end

  def valid_timezone
    return if timezone.blank? || ActiveSupport::TimeZone[timezone].present?

    errors.add(:timezone, "is not a recognized time zone")
  end

  def valid_workdays
    unless workdays.is_a?(Array) && workdays.any? && workdays.all? { |d| d.is_a?(Integer) && VALID_WEEKDAYS.include?(d) }
      errors.add(:workdays, "must include at least one weekday between 0 (Sunday) and 6 (Saturday)")
    end
  end

  def valid_time_window
    return if start_time_minutes.nil? || end_time_minutes.nil?

    if crosses_midnight?
      errors.add(:end_time_minutes, "cannot equal start_time_minutes") if end_time_minutes == start_time_minutes
    elsif end_time_minutes <= start_time_minutes
      errors.add(:end_time_minutes, "must be after start_time_minutes unless crosses_midnight is true")
    end
  end

  def archival_fields_consistent
    if active?
      errors.add(:archived_at, "must be blank while active") if archived_at.present?
      errors.add(:archived_by_user, "must be blank while active") if archived_by_user_id.present?
    elsif archived?
      errors.add(:archived_at, "must be present when archived") if archived_at.blank?
      errors.add(:archived_by_user, "must be present when archived") if archived_by_user_id.blank?
    end
  end
end
