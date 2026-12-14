# frozen_string_literal: true

class CompanyPaySchedule < ApplicationRecord
  FREQUENCIES = %w[weekly biweekly semimonthly monthly].freeze
  PERIOD_RULES = %w[manual weekly biweekly semimonthly semimonthly_nth_weekdays].freeze
  SEMIMONTHLY_FIRST_ORDINALS = PaySchedule::NthWeekdayCalendar::FIRST_ORDINALS
  SEMIMONTHLY_SECOND_ORDINALS = PaySchedule::NthWeekdayCalendar::SECOND_ORDINALS
  PAY_DATE_RULES = %w[manual days_after_period_end semimonthly_15th_and_month_end].freeze
  SOURCES = %w[operator_confirmed production_inferred legacy_system_default].freeze
  CONFIRMATION_STATUSES = %w[confirmed needs_confirmation].freeze
  MAX_PAY_DATE_OFFSET_DAYS = 7
  MIN_AIRE_PAY_DATE_OFFSET_DAYS = 2
  AIRE_PAY_DATE_OFFSET_ERROR = "AIRE needs payday at least two days after period end to allow an overnight time-tracking lock before payday."
  MAX_EXCEPTION_OFFSET_DAYS = 31
  PAYROLL_CUTOFF_DAYS_BEFORE = 7
  TIME_TRACKING_CUTOFF_RULES = %w[before_pay_date after_previous_regular_payday].freeze
  MAX_TIME_TRACKING_CUTOFF_DAYS = 31

  belongs_to :company
  belongs_to :confirmed_by, class_name: "User", optional: true
  has_many :pay_periods, dependent: :nullify

  validates :frequency, inclusion: { in: FREQUENCIES }
  validates :period_rule, inclusion: { in: PERIOD_RULES }
  validates :pay_date_rule, inclusion: { in: PAY_DATE_RULES }
  validates :source, inclusion: { in: SOURCES }
  validates :confirmation_status, inclusion: { in: CONFIRMATION_STATUSES }
  validates :timezone, :effective_on, presence: true
  validates :confirmed_by, :confirmed_at, presence: true, if: :confirmed?
  validates :notes, presence: true, length: { minimum: 5 }, if: :confirmed?
  validates :period_start_weekday, inclusion: { in: 0..6 }, allow_nil: true
  validates :semimonthly_weekday, inclusion: { in: 0..6 }, allow_nil: true
  validates :semimonthly_first_ordinal, inclusion: { in: SEMIMONTHLY_FIRST_ORDINALS }, allow_nil: true
  validates :semimonthly_second_ordinal, inclusion: { in: SEMIMONTHLY_SECOND_ORDINALS }, allow_nil: true
  validates :pay_date_offset_days,
            numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_EXCEPTION_OFFSET_DAYS },
            allow_nil: true
  validates :payroll_cutoff_days_before,
            inclusion: { in: [ PAYROLL_CUTOFF_DAYS_BEFORE ] }
  validates :payroll_cutoff_at_minutes,
            numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 1_439 }
  validates :time_tracking_cutoff_rule, inclusion: { in: TIME_TRACKING_CUTOFF_RULES }
  validates :time_tracking_cutoff_days,
            numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_TIME_TRACKING_CUTOFF_DAYS }
  # C-01 firm deadlines (payroll.firm_ops); nil uses PayrollOperationalDeadlines' defaults.
  validates :client_files_due_days_before_payday, :client_approval_due_days_before_payday,
            numericality: { only_integer: true, greater_than_or_equal_to: 0,
                            less_than_or_equal_to: PayrollOperationalDeadlines::MAX_DAYS_BEFORE_PAYDAY },
            allow_nil: true
  validate :ends_on_not_before_effective_on
  validate :automatic_period_rule_has_weekday
  validate :biweekly_rule_has_aligned_anchor
  validate :automatic_pay_date_rule_has_offset
  validate :aire_pay_date_offset_is_supported
  validate :new_pay_date_configuration_is_supported
  validate :fixed_semimonthly_paydays_require_semimonthly_periods
  validate :semimonthly_nth_weekdays_configuration
  validate :firm_deadline_offsets_ordered

  scope :effective_on, ->(date) {
    where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", date, date)
      .order(effective_on: :desc)
  }

  def self.for_date(company_id, date)
    effective_on(date).find_by(company_id: company_id)
  end

  def confirmed?
    confirmation_status == "confirmed"
  end

  def manual_dates?
    period_rule == "manual" || pay_date_rule == "manual"
  end

  def nth_weekday_schedule?
    period_rule == "semimonthly_nth_weekdays"
  end

  # The nominal payday for a period end. PaydayRule.decide_for applies the
  # company's weekend and holiday rule on top of it.
  def scheduled_pay_date_for(period_end)
    return unless period_end
    return period_end + pay_date_offset_days.days if pay_date_rule == "days_after_period_end" && pay_date_offset_days
    return unless pay_date_rule == "semimonthly_15th_and_month_end"

    # The first half is paid at month end; the second half is paid on the
    # following month's 15th. This is the nominal date; PaydayRule decides
    # whether a weekend or bank holiday moves it.
    period_end.day == 15 ? period_end.end_of_month : period_end.next_month.change(day: 15)
  end

  def payday_exception?
    pay_date_rule == "days_after_period_end" && pay_date_offset_days.to_i > MAX_PAY_DATE_OFFSET_DAYS
  end

  def payday_exception_expired_for?(period_end)
    payday_exception? && payday_exception_reason.present? && payday_exception_ends_on.present? &&
      period_end > payday_exception_ends_on
  end

  private

  def firm_deadline_offsets_ordered
    return if client_files_due_days_before_payday.nil? && client_approval_due_days_before_payday.nil?
    return unless [ client_files_due_days_before_payday, client_approval_due_days_before_payday ].compact.all?(Integer)
    return if PayrollOperationalDeadlines.files_due_offset(self) >= PayrollOperationalDeadlines.approval_due_offset(self)

    errors.add(:client_files_due_days_before_payday, "must be at least as many days before payday as client approval")
  end

  def aire_pay_date_offset_is_supported
    return unless pay_date_rule == "days_after_period_end" && pay_date_offset_days &&
      pay_date_offset_days < MIN_AIRE_PAY_DATE_OFFSET_DAYS
    return unless new_record? || will_save_change_to_pay_date_rule? || will_save_change_to_pay_date_offset_days? || will_save_change_to_company_id?
    return unless company && company.time_tracking_sources.active.exists?(source_type: "aire_services")

    errors.add(:pay_date_offset_days, AIRE_PAY_DATE_OFFSET_ERROR)
  end

  def new_pay_date_configuration_is_supported
    if pay_date_rule == "semimonthly_15th_and_month_end" && (new_record? || will_save_change_to_pay_date_rule?)
      errors.add(:pay_date_rule, "cannot use the legacy 15th/month-end preset. Choose a different pay-date rule.")
    end
    return unless pay_date_offset_days.to_i > MAX_PAY_DATE_OFFSET_DAYS
    return unless new_record? || will_save_change_to_pay_date_rule? || will_save_change_to_pay_date_offset_days?

    unless payday_exception? && confirmed? && confirmed_by&.super_admin?
      errors.add(:pay_date_offset_days, "must be at most #{MAX_PAY_DATE_OFFSET_DAYS} days after period end unless approved by a super admin")
      return
    end

    errors.add(:payday_exception_reason, "is required for paydays more than 7 days after period end") if payday_exception_reason.blank?
    errors.add(:payday_exception_reason, "must be 1,000 characters or fewer") if payday_exception_reason.to_s.length > 1_000
    if payday_exception_ends_on && effective_on && payday_exception_ends_on < effective_on
      errors.add(:payday_exception_ends_on, "must be on or after the effective date")
    end
  end

  def fixed_semimonthly_paydays_require_semimonthly_periods
    return unless pay_date_rule == "semimonthly_15th_and_month_end"
    return if frequency == "semimonthly" && period_rule == "semimonthly"

    errors.add(:pay_date_rule, "requires a semimonthly frequency and period rule")
  end

  def ends_on_not_before_effective_on
    return if ends_on.blank? || effective_on.blank? || ends_on >= effective_on

    errors.add(:ends_on, "must be on or after the effective date")
  end

  def automatic_period_rule_has_weekday
    return unless period_rule.in?(%w[weekly biweekly]) && period_start_weekday.nil?

    errors.add(:period_start_weekday, "is required for weekly and biweekly schedules")
  end

  def biweekly_rule_has_aligned_anchor
    return unless period_rule == "biweekly"

    if period_anchor_date.blank?
      errors.add(:period_anchor_date, "is required for a biweekly schedule")
    elsif period_start_weekday.present? && period_anchor_date.wday != period_start_weekday
      errors.add(:period_anchor_date, "must fall on the configured period start weekday")
    end
  end

  def automatic_pay_date_rule_has_offset
    return unless pay_date_rule == "days_after_period_end" && pay_date_offset_days.nil?

    errors.add(:pay_date_offset_days, "is required when pay date is based on the period end")
  end

  def semimonthly_nth_weekdays_configuration
    if nth_weekday_schedule?
      errors.add(:frequency, "must be semimonthly for a twice-a-month weekday schedule") unless frequency == "semimonthly"
      unless pay_date_rule == "days_after_period_end"
        errors.add(:pay_date_rule, "must be days after period end for a twice-a-month weekday schedule")
      end
      errors.add(:semimonthly_weekday, "is required for a twice-a-month weekday schedule") if semimonthly_weekday.nil?
      errors.add(:semimonthly_first_ordinal, "is required for a twice-a-month weekday schedule") if semimonthly_first_ordinal.nil?
      errors.add(:semimonthly_second_ordinal, "is required for a twice-a-month weekday schedule") if semimonthly_second_ordinal.nil?
      if semimonthly_first_ordinal.present? && semimonthly_second_ordinal.present? &&
          SEMIMONTHLY_FIRST_ORDINALS.include?(semimonthly_first_ordinal) &&
          SEMIMONTHLY_SECOND_ORDINALS.include?(semimonthly_second_ordinal) &&
          !PaySchedule::NthWeekdayCalendar.valid_ordinals?(semimonthly_first_ordinal, semimonthly_second_ordinal)
        errors.add(:semimonthly_second_ordinal, "must be at least two weeks after the first payday of the month")
      end
      errors.add(:period_start_weekday, "must be blank for a twice-a-month weekday schedule") if period_start_weekday.present?
      errors.add(:period_anchor_date, "must be blank for a twice-a-month weekday schedule") if period_anchor_date.present?
    else
      errors.add(:semimonthly_weekday, "is only allowed for twice-a-month weekday schedules") if semimonthly_weekday.present?
      errors.add(:semimonthly_first_ordinal, "is only allowed for twice-a-month weekday schedules") if semimonthly_first_ordinal.present?
      errors.add(:semimonthly_second_ordinal, "is only allowed for twice-a-month weekday schedules") if semimonthly_second_ordinal.present?
    end
  end
end
