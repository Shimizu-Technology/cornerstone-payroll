# frozen_string_literal: true

module Timekeeping
  # The stale-shift rule (kiosk spec 4.20, 8.12). An open shift is stale once
  # it has been open 14 hours, or 3 hours past the end of the occurrence of its
  # own schedule that its clock-in belongs to. The schedule is the one captured
  # on the clock-in's work choice record, never the worker's current
  # assignment, and a schedule edited after the clock-in falls back to the 14
  # hours, so a mid-shift change can't move the deadline. A date change alone
  # never makes a shift stale. Server times only.
  #
  # The 14, 3 and 12 hours are the company's timekeeping policy (p1.08 B5):
  # stale_shift_hours, stale_shift_post_schedule_hours and
  # unscheduled_long_shift_hours. The caller passes PolicySettings.for(company)
  # and the check carries the values it used, so the review records them.
  module StaleShiftCheck
    # A clock-in belongs to an occurrence from its start minus the early
    # clock-in window minus this, up to the occurrence's midpoint. Not policy.
    MATCH_LEAD_MINUTES = 60

    module_function

    # => { state: "stale" | "ok", reason: "elapsed" | "schedule" | nil,
    #      open_seconds:, occurrence: { start_at:, end_at: } | nil,
    #      thresholds: { "stale_shift_hours" =>, "stale_shift_post_schedule_hours" =>,
    #                    "unscheduled_long_shift_hours" => } }
    def call(shift:, at:, policy:)
      open = at.to_r - shift.clocked_in_at.to_r
      occurrence = matching_occurrence(shift)
      deadlines = { "elapsed" => shift.clocked_in_at + policy.stale_shift_hours.hours }
      deadlines["schedule"] = occurrence[:end_at] + policy.stale_shift_post_schedule_hours.hours if occurrence
      passed = deadlines.select { |_reason, deadline| at.to_r >= deadline.to_r }
      reason = passed.min_by { |_reason, deadline| deadline }&.first

      {
        state: reason ? "stale" : "ok",
        reason: reason,
        open_seconds: open.floor,
        occurrence: occurrence,
        thresholds: {
          "stale_shift_hours" => policy.stale_shift_hours,
          "stale_shift_post_schedule_hours" => policy.stale_shift_post_schedule_hours,
          "unscheduled_long_shift_hours" => policy.unscheduled_long_shift_hours
        }
      }
    end

    def stale?(check)
      check[:state] == "stale"
    end

    # No matching occurrence and open unscheduled_long_shift_hours (12 by
    # default) or more at the recorded time.
    def long_unscheduled?(check)
      check[:occurrence].nil? && check[:open_seconds] >= check[:thresholds].fetch("unscheduled_long_shift_hours").hours.to_i
    end

    # The threshold that made the check fire, in seconds: the elapsed or
    # schedule rule for a stale shift, the unscheduled rule otherwise.
    def threshold_seconds(check, check_reason)
      thresholds = check[:thresholds]
      case check_reason
      when "elapsed" then thresholds.fetch("stale_shift_hours").hours.to_i
      when "schedule" then thresholds.fetch("stale_shift_post_schedule_hours").hours.to_i
      when "long_unscheduled" then thresholds.fetch("unscheduled_long_shift_hours").hours.to_i
      end
    end

    # The session payload's active_shift.open_check (spec 8.3).
    def open_check(shift, at:, policy:)
      check = call(shift: shift, at: at, policy: policy)
      return { "state" => "ok" } unless stale?(check)

      {
        "state" => "stale",
        "reason" => check[:reason],
        "open_seconds" => check[:open_seconds],
        "occurrence" => serialize_occurrence(check[:occurrence], shift.timezone)
      }
    end

    def serialize_occurrence(occurrence, timezone)
      return nil unless occurrence

      {
        "start_at" => occurrence[:start_at].in_time_zone(timezone).iso8601,
        "end_at" => occurrence[:end_at].in_time_zone(timezone).iso8601
      }
    end

    # Looks at the clock-in's local date and the days either side, in the
    # schedule's time zone. On each workday an occurrence starts at
    # start_time_minutes and ends the same day, or the next when it crosses
    # midnight. When two match, the nearest start wins.
    def matching_occurrence(shift)
      schedule = shift.work_choice_record&.schedule
      return nil unless schedule
      return nil if schedule.updated_at > shift.clocked_in_at

      zone = ActiveSupport::TimeZone[schedule.timezone]
      return nil unless zone

      clocked_in_at = shift.clocked_in_at
      local_date = clocked_in_at.in_time_zone(zone).to_date
      workdays = Array(schedule.workdays).map(&:to_i)
      candidates = ((local_date - 1)..(local_date + 1)).filter_map do |date|
        next unless workdays.include?(date.wday)

        start_at = local_time(zone, date, schedule.start_time_minutes)
        end_at = local_time(zone, schedule.crosses_midnight ? date + 1 : date, schedule.end_time_minutes)
        next if end_at <= start_at

        window_start = start_at - (schedule.early_clock_in_minutes + MATCH_LEAD_MINUTES).minutes
        midpoint = start_at + ((end_at - start_at) / 2)
        next unless clocked_in_at >= window_start && clocked_in_at < midpoint

        { start_at: start_at, end_at: end_at }
      end
      candidates.min_by { |occurrence| (occurrence[:start_at] - clocked_in_at).abs }
    end

    def local_time(zone, date, minutes)
      zone.local(date.year, date.month, date.day, minutes / 60, minutes % 60)
    end
  end
end
