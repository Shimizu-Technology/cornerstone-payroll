# frozen_string_literal: true

module Timekeeping
  # Weekly overtime is allocated in date order, so hours later in a workweek
  # never change the regular and overtime split of its earlier days. They can
  # change the pay for those days only through a 29 CFR 778.115 weighted
  # regular rate: when the earlier days already hold overtime and the week's
  # hours may be paid at more than one rate. The native hours preview, payroll
  # source freshness and shift review all decide this the same way here.
  module LaterWorkweekDays
    module_function

    # Whether hours after the earlier days, in the workweek holding `dates`,
    # can change the pay for earlier days that hold `overtime_seconds`.
    def change_earlier_pay?(employee:, dates:, overtime_seconds:)
      overtime_seconds.to_i.positive? && !single_rate?(employee, dates)
    end

    # Every date pays at one and the same rate, as the native hours preview
    # prices it, so overtime is time and a half of that rate whatever hours the
    # other days of the workweek hold.
    def single_rate?(employee, dates)
      return false unless employee

      dates.map do |date|
        rates = employee.wage_rates_on(date)
        return false if rates.many?

        rate = rates.first
        rate ? [ rate.id, rate.rate.to_d ] : [ nil, employee.payroll_compensation_on(date).pay_rate.to_d ]
      end.uniq.one?
    end

    # The workweek's overtime through `context_end`, from the native worksheet
    # days, allocated as the native hours preview allocates it. Nil when the
    # days can't be allocated together (a mixed exemption week), so callers
    # treat the later days as material.
    def overtime_seconds_through(day_entries:, workweek_row:)
      thresholds = CompanyWorkweek.overtime_thresholds_for(workweek_row)
      daily = thresholds[:daily_overtime_threshold_hours]
      Timekeeping::PolicyEvaluator.allocate_workweek_overtime(
        day_entries: day_entries,
        weekly_threshold_seconds: thresholds[:weekly_overtime_threshold_hours].to_r * 3600,
        daily_threshold_seconds: daily ? (daily.to_r * 3600) : nil
      )[:overtime_seconds]
    rescue ArgumentError
      nil
    end
  end
end
