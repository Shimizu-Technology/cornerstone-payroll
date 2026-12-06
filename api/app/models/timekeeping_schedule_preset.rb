# frozen_string_literal: true

# A reusable shift template ("9:00 AM - 5:00 PM") the weekly board uses to
# bulk-create dated scheduled shifts. Archived instead of deleted.
class TimekeepingSchedulePreset < ApplicationRecord
  STATUSES = %w[active archived].freeze

  belongs_to :company
  belongs_to :created_by_user, class_name: "User"
  belongs_to :archived_by_user, class_name: "User", optional: true

  has_many :scheduled_shifts, class_name: "TimekeepingScheduledShift", foreign_key: :preset_id, dependent: :restrict_with_error

  scope :active, -> { where(status: "active") }
  scope :ordered, -> { order(Arel.sql("CASE WHEN status = 'active' THEN 0 ELSE 1 END, start_time_minutes ASC, lower(name) ASC, id ASC")) }

  before_validation { self.name = name.to_s.strip }

  validates :name, presence: true, length: { maximum: 120 }
  validates :start_time_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than: 1440 }
  validates :end_time_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than: 1440 }
  validates :early_clock_in_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 120 }
  validates :status, inclusion: { in: STATUSES }
  validate :valid_time_window

  def active?
    status == "active"
  end

  def archived?
    status == "archived"
  end

  private

  def valid_time_window
    return if start_time_minutes.nil? || end_time_minutes.nil?

    if crosses_midnight?
      # An overnight shift ends the next day, earlier on the clock than it started.
      errors.add(:end_time_minutes, "must be earlier than the start time for a shift that crosses midnight") if end_time_minutes >= start_time_minutes
    elsif end_time_minutes <= start_time_minutes
      errors.add(:end_time_minutes, "must be after the start time unless the shift crosses midnight")
    end
  end
end
