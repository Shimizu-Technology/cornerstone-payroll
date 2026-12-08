# frozen_string_literal: true

module Timekeeping
  # Clock-in window and attendance rules against the weekly schedule board
  # (parity with the Tax clock's validate_clock_in_time and
  # calculate_attendance_status):
  #
  # - A clock-in inside [start - early window, end) of a scheduled shift is
  #   allowed: before the start is early, up to start + the same window is on
  #   time, later is late.
  # - With a shift still ahead today, an earlier clock-in is refused
  #   (too_early). With today's shifts all over, it is refused (shift_ended).
  # - With nothing scheduled today the clock-in is allowed as unscheduled
  #   work. It needs manager review unless the worker's assignment in effect
  #   at the clock-in has Flexible hours. Either way the worked time is
  #   recorded.
  # - Tomorrow's shifts are matched too, so a shift starting just after
  #   midnight accepts a clock-in inside its early window late tonight.
  # - The company's clock rules (p3.02, Timekeeping::ClockRules) can replace
  #   every shift's early window with one company window, and can require a
  #   scheduled shift: then an unscheduled clock-in is refused
  #   (schedule_required) unless the worker has Flexible hours. A reviewer's
  #   staff-assisted clock-in (enforce_window: false) is the recovery path and
  #   is never refused here.
  #
  # Callers run evaluation inside their own locked clock transaction; this
  # module takes no locks. Schedule board writes hold Company FOR UPDATE, which
  # conflicts with the clock's Company FOR SHARE, so the schedule cannot change
  # underneath an evaluation.
  module Attendance
    TIME_ZONE = PayrollBusinessClock::TIME_ZONE
    UPCOMING_LOOKAHEAD_DAYS = 7

    Evaluation = Data.define(
      :outcome, :code, :message, :details, :at, :scheduled_shift,
      :attendance_status, :flexible_hours, :minutes_from_start, :early_clock_in_minutes
    ) do
      def refused?
        outcome == :refused
      end

      def unscheduled_review_required?
        attendance_status == "unscheduled" && !flexible_hours
      end
    end

    module_function

    def evaluate_clock_in(company:, clock_subject:, at:, enforce_window: true, rules: nil)
      rules ||= Timekeeping::ClockRules.for(company)
      flexible = flexible_hours_for(company: company, clock_subject: clock_subject, at: at)
      today = PayrollBusinessClock.date_for(at)
      rows = nearby_scheduled_shifts(company: company, clock_subject: clock_subject, from: today - 1, to: today + 1)

      matching = rows.select { |row| earliest_clock_in_at(row, rules) <= at && at < row.ends_at }.min_by { |row| [ row.starts_at, row.id ] }
      return matched(at: at, scheduled_shift: matching, flexible: flexible, rules: rules) if matching

      todays = rows.select { |row| row.work_date == today }
      if enforce_window
        upcoming = todays.select { |row| earliest_clock_in_at(row, rules) > at }.min_by { |row| [ row.starts_at, row.id ] }
        return too_early(at: at, scheduled_shift: upcoming, flexible: flexible, rules: rules) if upcoming

        ended = todays.select { |row| row.ends_at <= at }.max_by { |row| [ row.ends_at, row.id ] }
        return shift_ended(at: at, scheduled_shift: ended, flexible: flexible, rules: rules) if ended

        return schedule_required(at: at, flexible: flexible) if rules.schedule_required && !flexible
      end

      Evaluation.new(
        outcome: :allowed, code: nil, message: nil, details: {}, at: at, scheduled_shift: nil,
        attendance_status: "unscheduled", flexible_hours: flexible, minutes_from_start: nil, early_clock_in_minutes: nil
      )
    end

    # The company window when the clock rules set one, else the shift's own.
    def early_clock_in_minutes(row, rules)
      rules.early_clock_in_minutes.nil? ? row.early_clock_in_minutes : rules.early_clock_in_minutes
    end

    def earliest_clock_in_at(row, rules)
      row.starts_at - early_clock_in_minutes(row, rules).minutes
    end

    def record!(company:, clock_subject:, shift:, evaluation:, capture_channel:)
      scheduled = evaluation.scheduled_shift
      TimekeepingShiftAttendance.create!(
        company: company,
        clock_subject: clock_subject,
        shift: shift,
        scheduled_shift: scheduled,
        attendance_status: evaluation.attendance_status,
        capture_channel: capture_channel,
        flexible_hours: evaluation.flexible_hours,
        unscheduled_review_required: evaluation.unscheduled_review_required?,
        clocked_in_at: shift.clocked_in_at,
        scheduled_starts_at: scheduled&.starts_at,
        scheduled_ends_at: scheduled&.ends_at,
        early_clock_in_minutes: evaluation.early_clock_in_minutes,
        minutes_from_scheduled_start: evaluation.minutes_from_start,
        created_at: Time.current.floor(6)
      )
    end

    # What the worker's clock screen shows before a punch: today's shifts, the
    # next shift, and whether a clock-in right now would be accepted.
    def window_payload(company:, clock_subject:, now:, rules: nil)
      rules ||= Timekeeping::ClockRules.for(company)
      return empty_window(now, rules) unless clock_subject

      evaluation = evaluate_clock_in(company: company, clock_subject: clock_subject, at: now, rules: rules)
      today = PayrollBusinessClock.date_for(now)
      # Yesterday's overnight shift that is still running counts as today's.
      upcoming = TimekeepingScheduledShift.scheduled
        .where(company_id: company.id, clock_subject_id: clock_subject.id)
        .where(work_date: (today - 1)..(today + UPCOMING_LOOKAHEAD_DAYS))
        .ordered
        .to_a
      next_shift = upcoming.find { |row| row.ends_at > now }
      todays = upcoming.select { |row| row.work_date == today || (row.work_date == today - 1 && row.ends_at > now) }

      {
        "state" => window_state(evaluation),
        "message" => evaluation.message || window_message(evaluation),
        "flexible_hours" => evaluation.flexible_hours,
        "schedule_required" => rules.schedule_required,
        "today_shifts" => todays.map { |row| serialize_scheduled_shift(row, rules) },
        "next_shift" => next_shift ? serialize_scheduled_shift(next_shift, rules) : nil,
        "matched_shift" => evaluation.scheduled_shift && !evaluation.refused? ? serialize_scheduled_shift(evaluation.scheduled_shift, rules) : nil
      }
    end

    def shift_payload(attendance)
      return nil unless attendance

      {
        "status" => attendance.attendance_status,
        "capture_channel" => attendance.capture_channel,
        "flexible_hours" => attendance.flexible_hours,
        "unscheduled_review_required" => attendance.unscheduled_review_required,
        "scheduled_shift_id" => attendance.scheduled_shift_id&.to_s,
        "scheduled_starts_at" => format_instant(attendance.scheduled_starts_at),
        "scheduled_ends_at" => format_instant(attendance.scheduled_ends_at),
        "early_clock_in_minutes" => attendance.early_clock_in_minutes,
        "minutes_from_scheduled_start" => attendance.minutes_from_scheduled_start
      }
    end

    def serialize_scheduled_shift(row, rules = Timekeeping::ClockRules::DEFAULT)
      {
        "id" => row.id.to_s,
        "work_date" => row.work_date.iso8601,
        "starts_at" => format_instant(row.starts_at),
        "ends_at" => format_instant(row.ends_at),
        "early_clock_in_minutes" => early_clock_in_minutes(row, rules),
        "earliest_clock_in_at" => format_instant(earliest_clock_in_at(row, rules)),
        "duration_seconds" => row.duration_seconds,
        "crosses_midnight" => PayrollBusinessClock.date_for(row.ends_at - 1) != row.work_date
      }
    end

    # The assignment revision in effect at the clock-in, so a later Flexible
    # hours change never reclassifies earlier work.
    def flexible_hours_for(company:, clock_subject:, at:)
      TimekeepingWorkerAssignment
        .where(company_id: company.id, clock_subject_id: clock_subject.id)
        .where("assigned_at <= ? AND (superseded_at IS NULL OR superseded_at > ?)", at, at)
        .order(version: :desc, assigned_at: :desc, id: :desc)
        .pick(:flexible_hours) == true
    end

    def nearby_scheduled_shifts(company:, clock_subject:, from:, to:)
      TimekeepingScheduledShift.scheduled
        .where(company_id: company.id, clock_subject_id: clock_subject.id, work_date: from..to)
        .ordered
        .to_a
    end

    def matched(at:, scheduled_shift:, flexible:, rules:)
      minutes = ((at - scheduled_shift.starts_at) / 60).floor
      window = early_clock_in_minutes(scheduled_shift, rules)
      status = if at < scheduled_shift.starts_at
        "early"
      elsif at <= scheduled_shift.starts_at + window.minutes
        "on_time"
      else
        "late"
      end

      Evaluation.new(
        outcome: :allowed, code: nil, message: nil, details: {}, at: at, scheduled_shift: scheduled_shift,
        attendance_status: status, flexible_hours: flexible, minutes_from_start: minutes, early_clock_in_minutes: window
      )
    end

    def too_early(at:, scheduled_shift:, flexible:, rules:)
      earliest = earliest_clock_in_at(scheduled_shift, rules)
      minutes_until = ((earliest - at) / 60).ceil
      Evaluation.new(
        outcome: :refused,
        code: "clock_in_too_early",
        message: "Your shift starts at #{clock_time(scheduled_shift.starts_at)}. You can clock in from #{clock_time(earliest)}.",
        details: {
          "scheduled_shift" => serialize_scheduled_shift(scheduled_shift, rules),
          "earliest_clock_in_at" => format_instant(earliest),
          "minutes_until_clock_in" => minutes_until
        },
        at: at, scheduled_shift: scheduled_shift, attendance_status: nil, flexible_hours: flexible, minutes_from_start: nil,
        early_clock_in_minutes: early_clock_in_minutes(scheduled_shift, rules)
      )
    end

    def shift_ended(at:, scheduled_shift:, flexible:, rules:)
      Evaluation.new(
        outcome: :refused,
        code: "scheduled_shift_ended",
        message: "Your shift ended at #{clock_time(scheduled_shift.ends_at)}. Ask your manager to record any time you worked after it.",
        details: { "scheduled_shift" => serialize_scheduled_shift(scheduled_shift, rules) },
        at: at, scheduled_shift: scheduled_shift, attendance_status: nil, flexible_hours: flexible, minutes_from_start: nil,
        early_clock_in_minutes: early_clock_in_minutes(scheduled_shift, rules)
      )
    end

    # AIRE's "No shift scheduled for today. Contact your manager if you need to
    # work today." A reviewer can clock the worker in from Team.
    def schedule_required(at:, flexible:)
      Evaluation.new(
        outcome: :refused,
        code: "schedule_required",
        message: "You have no shift scheduled today, and this company needs one to clock in. Ask your manager to clock you in if you need to work.",
        details: { "schedule_required" => true },
        at: at, scheduled_shift: nil, attendance_status: nil, flexible_hours: flexible, minutes_from_start: nil, early_clock_in_minutes: nil
      )
    end

    def window_state(evaluation)
      if evaluation.refused?
        return { "clock_in_too_early" => "too_early", "schedule_required" => "schedule_required" }.fetch(evaluation.code, "shift_ended")
      end

      evaluation.attendance_status == "unscheduled" ? "unscheduled" : "open"
    end

    def window_message(evaluation)
      if evaluation.attendance_status == "unscheduled"
        return "You have no shift scheduled now." if evaluation.flexible_hours

        "You have no shift scheduled now. If you clock in, your manager reviews the time."
      else
        "Your shift runs #{clock_time(evaluation.scheduled_shift.starts_at)} to #{clock_time(evaluation.scheduled_shift.ends_at)}."
      end
    end

    def empty_window(_now, rules)
      if rules.schedule_required
        return {
          "state" => "schedule_required",
          "message" => "You have no shift scheduled today, and this company needs one to clock in. Ask your manager to clock you in if you need to work.",
          "flexible_hours" => false,
          "schedule_required" => true,
          "today_shifts" => [],
          "next_shift" => nil,
          "matched_shift" => nil
        }
      end

      {
        "state" => "unscheduled",
        "message" => "You have no shift scheduled now. If you clock in, your manager reviews the time.",
        "flexible_hours" => false,
        "schedule_required" => false,
        "today_shifts" => [],
        "next_shift" => nil,
        "matched_shift" => nil
      }
    end

    def clock_time(instant)
      instant.in_time_zone(TIME_ZONE).strftime("%-l:%M %p")
    end

    def format_instant(instant)
      instant&.in_time_zone(TIME_ZONE)&.iso8601
    end
  end
end
