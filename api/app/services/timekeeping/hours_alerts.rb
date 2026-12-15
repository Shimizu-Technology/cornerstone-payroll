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
  # reviewer denied does not count, as in AIRE, until a later correction
  # supersedes that denial.
  #
  # Review rows follow Timekeeping::ReviewVisibility: whether an alert fired is
  # judged on the worker's complete company time, while the hours shown to a
  # reviewer count only shifts in the review groups they are assigned to, so
  # another group's durations are never disclosed.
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
    def for_shifts(company:, shifts:, now:, rules: nil, assigned_group_ids: nil, historical_assignments_by_subject: nil)
      rules ||= Timekeeping::ClockRules.for(company)
      return {} if shifts.empty? || !rules.hours_alerts_on?

      week_starts = {}
      keyed = shifts.to_h { |shift| [ shift.id, effective_dates(shift, week_starts) ] }
      from = keyed.values.map { |dates| dates[:week_start] }.min
      to = keyed.values.map { |dates| dates[:week_start] }.max + 6
      totals = totals_for(
        company: company, subject_ids: shifts.map(&:clock_subject_id).uniq, from: from, to: to, now: now,
        assigned_group_ids: assigned_group_ids, historical_assignments_by_subject: historical_assignments_by_subject
      )
      shifts.to_h do |shift|
        dates = keyed[shift.id]
        subject_totals = totals[shift.clock_subject_id] || { days: {}, weeks: {}, visible_days: {}, visible_weeks: {} }
        day_seconds = subject_totals[:days][dates[:work_date]] || 0
        week_seconds = subject_totals[:weeks][dates[:week_start]] || 0
        [
          shift.id,
          build_payload(
            rules: rules, work_date: dates[:work_date], week_start: dates[:week_start],
            day_seconds: day_seconds, week_seconds: week_seconds,
            visible_day_seconds: subject_totals[:visible_days][dates[:work_date]] || 0,
            visible_week_seconds: subject_totals[:visible_weeks][dates[:week_start]] || 0,
            scoped: !assigned_group_ids.nil?
          )
        ]
      end
    end

    # `day_seconds` / `week_seconds` are the worker's complete company time and
    # decide `exceeded`; the visible pair is what the viewer may see. They are
    # the same for the worker's own screen.
    def build_payload(rules:, work_date:, week_start:, day_seconds:, week_seconds:, visible_day_seconds: day_seconds, visible_week_seconds: week_seconds, scoped: false)
      daily = threshold_payload(rules.daily_alert_minutes, day_seconds, visible_day_seconds, scoped)
      weekly = threshold_payload(rules.weekly_alert_minutes, week_seconds, visible_week_seconds, scoped)
      {
        "work_date" => work_date.iso8601,
        "workweek_started_on" => week_start.iso8601,
        "workweek_ends_on" => (week_start + 6).iso8601,
        "daily" => daily,
        "weekly" => weekly,
        "triggered" => daily&.fetch("exceeded") == true || weekly&.fetch("exceeded") == true
      }
    end

    def threshold_payload(minutes, worked_seconds, visible_seconds, scoped)
      return nil if minutes.nil?

      payload = { "threshold_minutes" => minutes, "worked_seconds" => visible_seconds, "exceeded" => worked_seconds > minutes * 60 }
      if scoped
        payload["scope"] = visible_seconds == worked_seconds ? Timekeeping::ReviewVisibility::SCOPE_COMPLETE : Timekeeping::ReviewVisibility::SCOPE_REVIEW_GROUPS
      end
      payload
    end

    # { subject_id => { days:, weeks:, visible_days:, visible_weeks: } }, each
    # { date => seconds }. The visible pair counts only shifts in the
    # reviewer's groups when `assigned_group_ids` is given.
    def totals_for(company:, subject_ids:, from:, to:, now:, assigned_group_ids: nil, historical_assignments_by_subject: nil)
      # Selected by the raw or latest-corrected interval, so a shift a
      # reviewer moved onto these dates from any earlier date still counts.
      zone = ActiveSupport::TimeZone[PayrollBusinessClock::TIME_ZONE]
      window_start = zone.local(from.year, from.month, from.day) - 2.days
      window_end = zone.local(to.year, to.month, to.day) + 3.days
      shifts = TimekeepingShift.not_undone.where(company_id: company.id, clock_subject_id: subject_ids)
        .overlapping_raw_or_effective_interval(window_start, window_end)
        .includes(:breaks, :corrections, :review_decisions, :work_choice_record)
        .to_a

      week_starts = {}
      shifts.each_with_object({}) do |shift, totals|
        next if denied?(shift)

        dates = effective_dates(shift, week_starts)
        next unless dates[:work_date].between?(from, to) || dates[:week_start].between?(from, to)

        seconds = effective_worked_seconds(shift, now)
        subject = totals[shift.clock_subject_id] ||= {
          days: Hash.new(0), weeks: Hash.new(0), visible_days: Hash.new(0), visible_weeks: Hash.new(0)
        }
        subject[:days][dates[:work_date]] += seconds
        subject[:weeks][dates[:week_start]] += seconds
        next unless visible_to?(shift, assigned_group_ids, historical_assignments_by_subject)

        subject[:visible_days][dates[:work_date]] += seconds
        subject[:visible_weeks][dates[:week_start]] += seconds
      end
    end

    def visible_to?(shift, assigned_group_ids, historical_assignments_by_subject)
      return true if assigned_group_ids.nil?

      Timekeeping::ShiftReview.shift_accessible_to_reviewer?(
        shift: shift, assigned_group_ids: assigned_group_ids, allow_unassigned: false,
        historical_assignments_by_subject: historical_assignments_by_subject
      )
    end

    # The effective work date (the latest correction's, else the shift's) and
    # the workweek that holds it under the company's workweek rule for that
    # date, the same rule worker_payload uses, so a workweek-start change
    # never splits one week's buckets. `week_starts` caches by date.
    def effective_dates(shift, week_starts = {})
      correction = latest_correction(shift)
      work_date = correction ? correction.corrected_clock_in_work_date : shift.clock_in_work_date
      week_start = week_starts[work_date] ||= workweek_start(shift.company_id, work_date)
      { work_date: work_date, week_start: week_start }
    end

    def effective_worked_seconds(shift, now)
      correction = latest_correction(shift)
      return correction.corrected_worked_seconds if correction

      Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: now, breaks: shift.breaks.to_a)
    end

    def latest_correction(shift)
      shift.corrections.max_by { |row| [ row.revision_number, row.id ] }
    end

    # A denial stands only until a later correction supersedes it, as in
    # ShiftReview's decision_covers_current_material?.
    def denied?(shift)
      decision = shift.review_decisions.max_by { |row| [ row.decision_number, row.id ] }
      return false unless decision&.review_status == "denied"

      correction = latest_correction(shift)
      decision.target_source_revision == (correction&.revision_number || 0) &&
        decision.shift_correction_id == correction&.id
    end

    def workweek_start(company_id, date)
      start_weekday = CompanyWorkweek.for_date(company_id, date)&.starts_on_weekday || 0
      date - ((date.wday - start_weekday) % 7)
    end
  end
end
