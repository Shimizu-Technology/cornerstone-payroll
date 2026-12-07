# frozen_string_literal: true

module Timekeeping
  # Daily and weekly hours alerts (p3.02, #875; AIRE's review_alerts).
  #
  # An alert shows once a worker's recorded time passes the company's daily
  # or weekly threshold (Timekeeping::ClockRules). It is informational: it
  # never changes pay, overtime or a review decision, and it shows only hours,
  # never a rate or wages.
  #
  # Time counts on the Guam work date the shift (or its latest correction)
  # started, and in the company workweek that holds that date, like the rest
  # of the clock. A shift still open counts the time worked so far; a shift a
  # reviewer denied does not count, as in AIRE.
  module HoursAlerts
    module_function

    # The worker's own clock screen: today and this workweek. Nil when the
    # company has no alert set.
    def worker_payload(company:, clock_subject:, now:, rules: nil)
      rules ||= Timekeeping::ClockRules.for(company)
      return nil unless rules.hours_alerts_on?

      today = PayrollBusinessClock.date_for(now)
      week_start = workweek_start(company.id, today)
      totals = clock_subject ? totals_for(company: company, subject_ids: [ clock_subject.id ], from: week_start, to: week_start + 6, now: now) : {}
      day_seconds = totals.dig(clock_subject&.id, :days, today) || 0
      week_seconds = totals.dig(clock_subject&.id, :weeks, week_start) || 0
      build_payload(rules: rules, work_date: today, week_start: week_start, day_seconds: day_seconds, week_seconds: week_seconds)
    end

    # Review rows: the alert state of each shift's own work date and
    # workweek, keyed by shift ID. Empty when the company has no alert set.
    def for_shifts(company:, shifts:, now:, rules: nil)
      rules ||= Timekeeping::ClockRules.for(company)
      return {} if shifts.empty? || !rules.hours_alerts_on?

      keyed = shifts.to_h { |shift| [ shift.id, effective_dates(shift) ] }
      from = keyed.values.map { |dates| dates[:week_start] }.min
      to = keyed.values.map { |dates| dates[:week_start] }.max + 6
      totals = totals_for(company: company, subject_ids: shifts.map(&:clock_subject_id).uniq, from: from, to: to, now: now)
      shifts.to_h do |shift|
        dates = keyed[shift.id]
        subject_totals = totals[shift.clock_subject_id] || { days: {}, weeks: {} }
        [
          shift.id,
          build_payload(
            rules: rules, work_date: dates[:work_date], week_start: dates[:week_start],
            day_seconds: subject_totals[:days][dates[:work_date]] || 0,
            week_seconds: subject_totals[:weeks][dates[:week_start]] || 0
          )
        ]
      end
    end

    def build_payload(rules:, work_date:, week_start:, day_seconds:, week_seconds:)
      daily = threshold_payload(rules.daily_alert_minutes, day_seconds)
      weekly = threshold_payload(rules.weekly_alert_minutes, week_seconds)
      {
        "work_date" => work_date.iso8601,
        "workweek_started_on" => week_start.iso8601,
        "workweek_ends_on" => (week_start + 6).iso8601,
        "daily" => daily,
        "weekly" => weekly,
        "triggered" => daily&.fetch("exceeded") == true || weekly&.fetch("exceeded") == true
      }
    end

    def threshold_payload(minutes, worked_seconds)
      return nil if minutes.nil?

      { "threshold_minutes" => minutes, "worked_seconds" => worked_seconds, "exceeded" => worked_seconds > minutes * 60 }
    end

    # { subject_id => { days: { date => seconds }, weeks: { week_start => seconds } } }
    def totals_for(company:, subject_ids:, from:, to:, now:)
      # A correction can move a shift's work date by up to a day either way.
      zone = ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE]
      window_start = zone.local(from.year, from.month, from.day) - 2.days
      window_end = zone.local(to.year, to.month, to.day) + 3.days
      shifts = TimekeepingShift.where(company_id: company.id, clock_subject_id: subject_ids)
        .where(clocked_in_at: window_start...window_end)
        .includes(:breaks, :corrections, :review_decisions)
        .to_a

      shifts.each_with_object({}) do |shift, totals|
        next if denied?(shift)

        dates = effective_dates(shift)
        next unless dates[:work_date].between?(from, to) || dates[:week_start].between?(from, to)

        seconds = effective_worked_seconds(shift, now)
        subject = totals[shift.clock_subject_id] ||= { days: Hash.new(0), weeks: Hash.new(0) }
        subject[:days][dates[:work_date]] += seconds
        subject[:weeks][dates[:week_start]] += seconds
      end
    end

    def effective_dates(shift)
      correction = latest_correction(shift)
      if correction
        { work_date: correction.corrected_clock_in_work_date, week_start: correction.corrected_workweek_started_on }
      else
        { work_date: shift.clock_in_work_date, week_start: shift.workweek_started_on }
      end
    end

    def effective_worked_seconds(shift, now)
      correction = latest_correction(shift)
      return correction.corrected_worked_seconds if correction

      Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: now, breaks: shift.breaks.to_a)
    end

    def latest_correction(shift)
      shift.corrections.max_by { |row| [ row.revision_number, row.id ] }
    end

    def denied?(shift)
      shift.review_decisions.max_by { |row| [ row.decision_number, row.id ] }&.review_status == "denied"
    end

    def workweek_start(company_id, date)
      start_weekday = CompanyWorkweek.for_date(company_id, date)&.starts_on_weekday || 0
      date - ((date.wday - start_weekday) % 7)
    end
  end
end
