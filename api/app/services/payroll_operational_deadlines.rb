# frozen_string_literal: true

# C-01 firm schedule dates for one pay cycle while payroll.firm_ops is on:
# when the client's files are due and when the client must approve, both
# counted in calendar days before payday. These are Cornerstone's own working
# deadlines, never statutory tax deposit dates, and they never move
# CompanyPaySchedule#payroll_cutoff_days_before (the locked 7-day cutoff).
#
# A computed date that lands on a weekend or Guam holiday moves to the prior
# Guam business day. Years outside BusinessCalendar::SUPPORTED_YEARS move to
# the prior weekday instead and add a warning; this never raises. Every date is
# clamped so end_date <= files_due_on <= approval_due_on <= pay_date.
class PayrollOperationalDeadlines
  DEFAULT_FILES_DUE_DAYS_BEFORE_PAYDAY = 4
  DEFAULT_APPROVAL_DUE_DAYS_BEFORE_PAYDAY = 2
  MAX_DAYS_BEFORE_PAYDAY = 31

  Result = Data.define(
    :files_due_on, :approval_due_on, :pay_date,
    :files_due_overridden, :approval_due_overridden,
    :files_due_saved_override, :approval_due_saved_override,
    :files_due_clamped, :approval_due_clamped,
    :warnings
  ) do
    def as_json(*)
      {
        files_due_on: files_due_on&.iso8601,
        approval_due_on: approval_due_on&.iso8601,
        pay_date: pay_date&.iso8601,
        files_due_overridden: files_due_overridden,
        approval_due_overridden: approval_due_overridden,
        files_due_saved_override: files_due_saved_override&.iso8601,
        approval_due_saved_override: approval_due_saved_override&.iso8601,
        files_due_clamped: files_due_clamped,
        approval_due_clamped: approval_due_clamped,
        warnings: warnings
      }
    end
  end

  class << self
    def files_due_offset(schedule)
      schedule&.client_files_due_days_before_payday || DEFAULT_FILES_DUE_DAYS_BEFORE_PAYDAY
    end

    def approval_due_offset(schedule)
      schedule&.client_approval_due_days_before_payday || DEFAULT_APPROVAL_DUE_DAYS_BEFORE_PAYDAY
    end

    # end_date: the pay period's last day. files_due_on / approval_due_on:
    # per-period overrides from PayrollSubmissionPeriod, used in place of the
    # computed dates.
    def call(end_date:, pay_date:, schedule: nil, files_due_on: nil, approval_due_on: nil)
      if end_date.nil? || pay_date.nil?
        return Result.new(
          files_due_on: nil, approval_due_on: nil, pay_date: nil,
          files_due_overridden: false, approval_due_overridden: false,
          files_due_saved_override: nil, approval_due_saved_override: nil,
          files_due_clamped: false, approval_due_clamped: false,
          warnings: []
        )
      end

      warnings = []
      # A payday before the period ends leaves no room; both dates fall on payday.
      floor = [ end_date, pay_date ].min

      # Only compute business-day shifts (and unsupported-year warnings) for dates
      # that are not manually overridden.
      files = if files_due_on
        clamp(files_due_on, floor, pay_date)
      else
        clamp(prior_business_day(pay_date - files_due_offset(schedule), warnings), floor, pay_date)
      end
      approval = if approval_due_on
        clamp(approval_due_on, floor, pay_date)
      else
        clamp(prior_business_day(pay_date - approval_due_offset(schedule), warnings), floor, pay_date)
      end

      # One override never pushes the other date out of order.
      approval = [ approval, files ].max if approval_due_on.nil?
      files = [ files, approval ].min

      # Clamping can pull a computed date forward into an unsupported year
      # (for example end_date=2028-01-01 after walking back into 2027).
      [ [ files_due_on, files ], [ approval_due_on, approval ] ].each do |override, final_date|
        next unless override.nil? && final_date
        next if BusinessCalendar::SUPPORTED_YEARS.include?(final_date.year)

        warnings << unsupported_year_warning(final_date.year)
      end

      Result.new(
        files_due_on: files,
        approval_due_on: approval,
        pay_date: pay_date,
        files_due_overridden: !files_due_on.nil?,
        approval_due_overridden: !approval_due_on.nil?,
        files_due_saved_override: files_due_on,
        approval_due_saved_override: approval_due_on,
        files_due_clamped: !files_due_on.nil? && files != files_due_on,
        approval_due_clamped: !approval_due_on.nil? && approval != approval_due_on,
        warnings: warnings.uniq
      )
    end

    def for_submission_period(period, schedule: period.company_pay_schedule)
      call(end_date: period.end_date, pay_date: period.pay_date, schedule: schedule,
        files_due_on: period.files_due_on, approval_due_on: period.approval_due_on)
    end

    def unsupported_year_warning(year)
      "Guam holidays for #{year} aren't loaded yet, so firm dates in #{year} skip weekends only. Check them against the holiday calendar."
    end

    # The Guam business-day rule shared with FulfillmentSteps::DueDateCalculator.
    # A year outside BusinessCalendar::SUPPORTED_YEARS counts Monday to Friday
    # and adds a warning to warnings instead of raising.
    def business_day?(date, warnings)
      if BusinessCalendar::SUPPORTED_YEARS.include?(date.year)
        BusinessCalendar.business_day?(date, jurisdiction: :guam)
      else
        warnings << unsupported_year_warning(date.year)
        !(date.saturday? || date.sunday?)
      end
    end

    private

    def clamp(date, floor, ceiling)
      date.clamp(floor, ceiling)
    end

    # Each step checks its own year, so a shift that crosses into an
    # unsupported year (for example Jan 2, 2026 back into Dec 2025) falls
    # back to weekdays from that point on.
    def prior_business_day(date, warnings)
      cursor = date
      cursor -= 1 until business_day?(cursor, warnings)
      cursor
    end
  end
end
