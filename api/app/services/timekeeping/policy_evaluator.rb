# frozen_string_literal: true

module Timekeeping
  # Evaluates Guam / FLSA timekeeping capture policies (breaks, meal waivers,
  # and 14-hour split-shift spans) from append-only shift/break/exception evidence.
  # Supplies capture/evidence and totals only (no wage payout calculation).
  module PolicyEvaluator
    QUALIFYING_UNPAID_MEAL_SECONDS = TimekeepingBreak::QUALIFYING_UNPAID_MEAL_SECONDS
    MEAL_REQUIRED_THRESHOLD_SECONDS = 5 * 3600
    MEAL_WAIVER_MAX_WORKDAY_SECONDS = 6 * 3600
    SPLIT_SHIFT_MAX_SPAN_SECONDS = 14 * 3600
    SPLIT_SHIFT_WINDOW_SECONDS = 24 * 3600

    module_function

    def break_totals(breaks)
      completed = breaks.select(&:completed?)
      paid_rest_seconds = completed.select(&:paid_rest?).sum { |b| b.duration_seconds.to_i }
      unpaid_meal_seconds = completed.select(&:unpaid_meal?).sum { |b| b.duration_seconds.to_i }
      on_duty_meal_seconds = completed.select(&:on_duty_meal?).sum { |b| b.duration_seconds.to_i }
      qualifying_meals = completed.select(&:qualifying_unpaid_meal?)
      qualifying_unpaid_meal_seconds = qualifying_meals.sum { |b| b.duration_seconds.to_i }
      paid_break_seconds = completed.select(&:paid?).sum { |b| b.duration_seconds.to_i }
      unpaid_break_seconds = completed.reject(&:paid?).sum { |b| b.duration_seconds.to_i }

      {
        "paid_rest_seconds" => paid_rest_seconds,
        "unpaid_meal_seconds" => unpaid_meal_seconds,
        "on_duty_meal_seconds" => on_duty_meal_seconds,
        "qualifying_unpaid_meal_seconds" => qualifying_unpaid_meal_seconds,
        "paid_break_seconds" => paid_break_seconds,
        "unpaid_break_seconds" => unpaid_break_seconds,
        "qualifying_unpaid_meal_count" => qualifying_meals.length
      }
    end

    def worked_seconds_for(clocked_in_at:, clocked_out_at:, breaks:)
      elapsed = TimekeepingShift.rounded_interval_seconds(clocked_in_at, clocked_out_at)
      totals = break_totals(breaks)
      worked = [ elapsed - totals.fetch("unpaid_break_seconds"), 0 ].max
      {
        elapsed_seconds: elapsed,
        worked_seconds: worked,
        paid_break_seconds: totals.fetch("paid_break_seconds"),
        unpaid_break_seconds: totals.fetch("unpaid_break_seconds")
      }
    end

    def effective_worked_seconds(shift, now:, breaks: nil)
      return shift.worked_seconds if shift.completed? && !shift.worked_seconds.nil?

      end_instant = shift.clocked_out_at || now
      return 0 if end_instant < shift.clocked_in_at

      break_rows = breaks || shift.breaks.to_a
      worked_seconds_for(clocked_in_at: shift.clocked_in_at, clocked_out_at: end_instant, breaks: break_rows)[:worked_seconds]
    end

    def workday_worked_seconds(shifts:, work_date:, now:, extra_shift_worked_seconds: 0)
      total = extra_shift_worked_seconds.to_i
      shifts.each do |row|
        next unless row.clock_in_work_date == work_date

        total += effective_worked_seconds(row, now: now)
      end
      total
    end

    def split_shift_analysis(shift:, related_shifts:, now:)
      candidates = related_shifts.reject { |other| other.id.present? && shift.id.present? && other.id == shift.id }
      shift_end = shift.clocked_out_at || now
      best = nil

      candidates.each do |other|
        other_end = other.clocked_out_at || now
        first, second = shift.clocked_in_at <= other.clocked_in_at ? [ shift, other ] : [ other, shift ]
        first_end = first.equal?(shift) ? shift_end : other_end
        second_end = second.equal?(shift) ? shift_end : other_end

        # A split shift has two distinct shifts separated by a non-working gap
        # whose start times fall within the same 24-hour window.
        next unless first.clocked_out_at.present?
        next unless second.clocked_in_at > first_end
        next unless (second.clocked_in_at - first.clocked_in_at) < SPLIT_SHIFT_WINDOW_SECONDS

        span_seconds = TimekeepingShift.rounded_interval_seconds(first.clocked_in_at, second_end)
        first_date = first.clock_in_work_date
        second_end_date = second.clock_out_work_date || PayrollBusinessClock.date_for(second_end)
        overnight = second_end_date > first_date

        if best.nil? || span_seconds > best[:span_seconds]
          best = {
            span_seconds: span_seconds,
            overnight: overnight,
            related_shift_id: other.id
          }
        end
      end

      if best
        {
          split_shift_detected: true,
          split_shift_span_seconds: best[:span_seconds],
          split_shift_exceeds_14_hours: best[:span_seconds] > SPLIT_SHIFT_MAX_SPAN_SECONDS,
          overnight_split_shift: best[:overnight],
          related_shift_id: best[:related_shift_id]
        }
      else
        {
          split_shift_detected: false,
          split_shift_span_seconds: nil,
          split_shift_exceeds_14_hours: false,
          overnight_split_shift: false,
          related_shift_id: nil
        }
      end
    end

    def shift_policy_summary(shift:, breaks:, exceptions:, related_shifts:, now:)
      totals = break_totals(breaks)
      end_instant = shift.clocked_out_at || now
      elapsed_seconds = end_instant >= shift.clocked_in_at ? TimekeepingShift.rounded_interval_seconds(shift.clocked_in_at, end_instant) : 0
      shift_worked = effective_worked_seconds(shift, now: now, breaks: breaks)

      same_day_shifts = related_shifts.select { |row| row.clock_in_work_date == shift.clock_in_work_date }
      same_day_shifts = same_day_shifts + [ shift ] unless same_day_shifts.any? { |row| row.id.present? && row.id == shift.id }
      day_worked = same_day_shifts.sum do |row|
        row.id.present? && row.id == shift.id ? shift_worked : effective_worked_seconds(row, now: now)
      end

      qualifying_unpaid_meal_taken = totals.fetch("qualifying_unpaid_meal_count").positive?
      on_duty_meal_taken = breaks.any? { |b| b.completed? && b.on_duty_meal? }
      meal_required = day_worked > MEAL_REQUIRED_THRESHOLD_SECONDS
      meal_waiver_eligible = day_worked <= MEAL_WAIVER_MAX_WORKDAY_SECONDS
      meal_waiver_recorded = exceptions.any? { |e| e.exception_type == "meal_waiver" && e.worker_consented? && e.employer_consented? }
      meal_waiver_effective = meal_waiver_recorded && meal_waiver_eligible

      split = split_shift_analysis(shift: shift, related_shifts: related_shifts, now: now)
      split_emergency_recorded = exceptions.any? do |e|
        e.exception_type == "split_shift_emergency" && e.extraordinary_emergency?
      end

      {
        "elapsed_seconds" => elapsed_seconds,
        "workday_worked_seconds" => day_worked,
        "qualifying_unpaid_meal_taken" => qualifying_unpaid_meal_taken,
        "on_duty_meal_taken" => on_duty_meal_taken,
        "meal_required" => meal_required,
        "meal_waiver_eligible" => meal_waiver_eligible,
        "meal_waiver_recorded" => meal_waiver_recorded,
        "meal_waiver_effective" => meal_waiver_effective,
        "split_shift_detected" => split[:split_shift_detected],
        "split_shift_span_seconds" => split[:split_shift_span_seconds],
        "split_shift_exceeds_14_hours" => split[:split_shift_exceeds_14_hours],
        "overnight_split_shift" => split[:overnight_split_shift],
        "split_shift_emergency_recorded" => split_emergency_recorded
      }
    end
  end
end
