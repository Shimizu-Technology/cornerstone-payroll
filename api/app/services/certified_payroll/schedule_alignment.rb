# frozen_string_literal: true

module CertifiedPayroll
  # Whether the company's pay periods line up with its workweek
  # (docs/certified-payroll/CALCULATION_DESIGN.md §5.2 "Computed alignment
  # check"). A covered workweek may be paid on only one paycheck until
  # cross-paycheck allocation exists (G6), so a period that doesn't start on
  # the workweek's first day, or isn't a whole number of workweeks, splits
  # covered weeks. A warning, not a blocker: a company may run private-hours
  # weeks for a while. Read only.
  module ScheduleAlignment
    PROJECTED_PERIODS = 6
    WARNING = "Covered work needs a weekly pay schedule aligned to the workweek. These pay periods split a workweek, " \
      "so certified hours in the split weeks can't be approved"

    module_function

    # A warning message naming the misaligned periods, or nil when aligned.
    def warning(company, from: Date.current)
      schedule = CompanyPaySchedule.for_date(company.id, from)
      unless schedule&.confirmed?
        return "Confirm the company pay schedule so certified payroll can check that pay periods line up with the workweek."
      end

      periods = project(schedule, from)
      return "Pay periods on this schedule are entered by hand, so their alignment with the workweek is checked on each payroll." if periods.nil?

      misaligned = periods.reject { |start_date, end_date| aligned?(company, start_date, end_date) }
      return if misaligned.empty?

      listed = misaligned.map { |start_date, end_date| "#{start_date.strftime('%b %-d')}–#{end_date.strftime('%b %-d')}" }.join(", ")
      "#{WARNING}: #{listed}."
    end

    def aligned?(company, start_date, end_date)
      week = CompanyWorkweek.for_date(company.id, start_date)
      start_weekday = week&.starts_on_weekday || 0
      start_date.wday == start_weekday && ((end_date - start_date).to_i + 1) % 7 == 0
    end

    # The next periods on the schedule, or nil for hand-entered dates.
    def project(schedule, from)
      case schedule.period_rule
      when "weekly", "biweekly"
        length = schedule.period_rule == "weekly" ? 7 : 14
        anchor = schedule.period_anchor_date || schedule.effective_on
        anchor += (schedule.period_start_weekday - anchor.wday) % 7 if schedule.period_rule == "weekly" && schedule.period_start_weekday
        start = anchor + ((from - anchor).to_i.div(length) * length)
        Array.new(PROJECTED_PERIODS) { |index| [ start + (index * length), start + (index * length) + length - 1 ] }
      when "semimonthly_nth_weekdays"
        nth_weekday_periods(schedule, from)
      when "semimonthly"
        month = from.beginning_of_month
        Array.new(PROJECTED_PERIODS) do |index|
          first = (month >> (index / 2))
          index.even? ? [ first, first + 14 ] : [ first + 15, first.end_of_month ]
        end
      end
    end

    # Twice a month on set weekdays: each period runs from the day after the
    # previous one ends, so walk forward from the period holding `from`.
    def nth_weekday_periods(schedule, from)
      periods = [ PaySchedule::NthWeekdayCalendar.period_containing(schedule, from) ]
      while periods.last && periods.size < PROJECTED_PERIODS
        periods << PaySchedule::NthWeekdayCalendar.period_containing(schedule, periods.last.last + 1)
      end
      periods.compact.presence
    end
  end
end
