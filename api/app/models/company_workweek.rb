# frozen_string_literal: true

class CompanyWorkweek < ApplicationRecord
  SOURCES = CompanyPaySchedule::SOURCES
  CONFIRMATION_STATUSES = CompanyPaySchedule::CONFIRMATION_STATUSES
  DEFAULT_WEEKLY_OVERTIME_THRESHOLD_HOURS = BigDecimal("40")
  MAX_WEEKLY_OVERTIME_THRESHOLD_HOURS = BigDecimal("40")

  belongs_to :company
  belongs_to :confirmed_by, class_name: "User", optional: true
  has_many :pay_periods, dependent: :nullify

  validates :starts_on_weekday, inclusion: { in: 0..6 }
  validates :starts_at_minutes,
            numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than: 1.day.in_minutes }
  validates :source, inclusion: { in: SOURCES }
  validates :confirmation_status, inclusion: { in: CONFIRMATION_STATUSES }
  validates :timezone, :effective_on, presence: true
  validates :weekly_overtime_threshold_hours,
            presence: true,
            numericality: { greater_than: 0, less_than_or_equal_to: MAX_WEEKLY_OVERTIME_THRESHOLD_HOURS }
  validates :daily_overtime_threshold_hours,
            numericality: { greater_than: 0, less_than_or_equal_to: 24 },
            allow_nil: true
  validates :confirmed_by, :confirmed_at, presence: true, if: :confirmed?
  validates :notes, presence: true, length: { minimum: 5 }, if: :confirmed?
  validate :ends_on_not_before_effective_on
  validate :date_only_boundary_must_start_at_midnight, if: :will_save_change_to_starts_at_minutes?

  scope :effective_on, ->(date) {
    where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", date, date)
      .order(effective_on: :desc)
  }

  def self.for_date(company_id, date)
    effective_on(date).find_by(company_id: company_id)
  end

  def self.overtime_thresholds_for(workweek)
    {
      weekly_overtime_threshold_hours: (workweek&.weekly_overtime_threshold_hours || DEFAULT_WEEKLY_OVERTIME_THRESHOLD_HOURS).to_d,
      daily_overtime_threshold_hours: workweek&.daily_overtime_threshold_hours&.to_d
    }
  end

  def self.custom_overtime_thresholds?(workweek)
    thresholds = overtime_thresholds_for(workweek)
    thresholds[:weekly_overtime_threshold_hours] != DEFAULT_WEEKLY_OVERTIME_THRESHOLD_HOURS ||
      thresholds[:daily_overtime_threshold_hours].present?
  end

  # Whether hours past 40 in a week are the only overtime for all of these
  # dates: no lower weekly limit and no daily one, now or from a change partway.
  def self.only_weekly_forty?(company_id, from, to)
    [ for_date(company_id, from), *where(company_id: company_id, effective_on: from..to) ].none? { |workweek| custom_overtime_thresholds?(workweek) }
  end

  def self.overtime_thresholds_evidence(workweek)
    return nil unless custom_overtime_thresholds?(workweek)

    thresholds = overtime_thresholds_for(workweek)
    {
      "weekly_overtime_threshold_hours" => thresholds[:weekly_overtime_threshold_hours].to_f,
      "daily_overtime_threshold_hours" => thresholds[:daily_overtime_threshold_hours]&.to_f
    }
  end

  def confirmed?
    confirmation_status == "confirmed"
  end

  def same_boundary_as?(other)
    starts_on_weekday == other.starts_on_weekday &&
      starts_at_minutes == other.starts_at_minutes &&
      timezone == other.timezone
  end

  def effective_weekly_overtime_threshold_hours
    (weekly_overtime_threshold_hours || DEFAULT_WEEKLY_OVERTIME_THRESHOLD_HOURS).to_d
  end

  def custom_overtime_thresholds?
    self.class.custom_overtime_thresholds?(self)
  end

  def overtime_thresholds_evidence
    self.class.overtime_thresholds_evidence(self)
  end

  def weekly_overtime_threshold_seconds_rational
    effective_weekly_overtime_threshold_hours.to_r * 3600
  end

  def daily_overtime_threshold_seconds_rational
    return nil if daily_overtime_threshold_hours.blank?

    daily_overtime_threshold_hours.to_d.to_r * 3600
  end

  def same_overtime_thresholds_as?(other)
    return false unless other

    effective_weekly_overtime_threshold_hours == other.effective_weekly_overtime_threshold_hours &&
      daily_overtime_threshold_hours&.to_d == other.daily_overtime_threshold_hours&.to_d
  end

  private

  def ends_on_not_before_effective_on
    return if ends_on.blank? || effective_on.blank? || ends_on >= effective_on

    errors.add(:ends_on, "must be on or after the effective date")
  end

  def date_only_boundary_must_start_at_midnight
    return if starts_at_minutes.to_i.zero?

    errors.add(:starts_at_minutes, "must be midnight until timestamp-based workweek boundaries are supported")
  end
end
