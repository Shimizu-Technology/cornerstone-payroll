# frozen_string_literal: true

module Timekeeping
  # "I stopped earlier": a worker closes their own open shift at the earlier
  # time they actually stopped, and an open break at the time it actually
  # ended. One rule set for every channel: the phone clock's missed clock-out
  # recovery uses it now, and the kiosk can call it the same way.
  #
  # Two steps, so a refused request writes nothing:
  #   plan   validates against the locked shift and returns a Plan, or a
  #          Rejection the caller stores in its own outcome format.
  #   apply! ends the break (with the long-break review when it ran long) and
  #          closes the shift with recomputed totals.
  # The caller holds the clock subject and shift FOR UPDATE, checks period
  # locks and the future, and records its own punch, recovery event and
  # outcome. Nothing here is auto-approved: the caller decides review.
  module EarlierClockOut
    # detail says what the caller should attach: :shift, :active_shift,
    # :active_shift_and_break, :conflicting_shift or nil. invalid_request
    # marks a malformed request the caller raises instead of storing.
    Rejection = Struct.new(:code, :message, :detail, :conflicting_shift, :invalid_request, keyword_init: true)
    Plan = Struct.new(
      :shift, :clocked_out_at, :active_break, :active_break_ended_at, :break_rule, :break_relief, :break_comp,
      :completed_breaks, :simulated_breaks, :out_calendar, :computed,
      keyword_init: true
    )

    module_function

    def plan(shift:, clocked_out_at:, active_break_id: nil, active_break_ended_at: nil, active_break_fully_relieved: nil,
             policy: PolicySettings.for(shift.company))
      company_id = shift.company_id
      return reject("shift_already_completed", "This shift is already clocked out.", :shift) if shift.completed?
      if clocked_out_at < shift.clocked_in_at
        return reject("invalid_clock_out_time", "Recovered clock-out time cannot be earlier than clock-in time.")
      end
      # A recorded work category switch (p3.02) must stay inside the shift.
      if (switched_at = ShiftClosure.latest_switch_at(shift)) && clocked_out_at < switched_at
        return reject("invalid_clock_out_time", "Recovered clock-out time cannot be earlier than your last work category switch.")
      end

      active_break = shift.breaks.where(company_id: company_id).active.lock("FOR UPDATE").first
      completed_breaks = shift.breaks.where(company_id: company_id).completed.chronological.to_a
      break_rule = nil
      break_relief = nil
      break_comp = nil

      if shift.on_break? || active_break
        unless active_break
          return reject("inconsistent_active_break", "This shift is marked on break, but no active break record was found.", :active_shift)
        end
        if active_break_ended_at.present? && active_break.id != active_break_id
          return reject("break_mismatch", "Confirm the active break before recovering clock-out. Refresh your clock status and try again.",
            :active_shift_and_break)
        end
        if active_break_ended_at.nil?
          return reject("active_break_end_required", "Supply the actual time your active break ended before recovering clock-out.",
            :active_shift_and_break)
        end
        if active_break.on_duty_meal? && active_break_fully_relieved == true
          return Rejection.new(code: "invalid_break_relief", message: "An on-duty meal cannot be marked as fully relieved of duty.",
            invalid_request: true)
        end
        if active_break_ended_at < active_break.started_at || active_break_ended_at < shift.clocked_in_at
          return reject("invalid_break_time", "Recovered break end time cannot be earlier than break start time.")
        end
        if active_break_ended_at > clocked_out_at
          return reject("invalid_break_time", "Recovered break end time cannot be later than recovered clock-out time.")
        end
        if shift.breaks.where(company_id: company_id).where.not(id: active_break.id)
            .overlapping_interval(active_break.started_at, active_break_ended_at).exists?
          return reject("overlapping_break", "Recovered break interval overlaps an existing break on this shift.")
        end

        # Measured to the worker's stated end (kiosk spec 8.11). The worker's
        # real answer goes to the long-break rule; the company's no-question
        # default applies after it (MealReliefPolicy).
        break_rule, break_relief, break_comp = MealReliefPolicy.evaluate(
          policy: policy,
          break_type: active_break.break_type,
          started_at: active_break.started_at,
          ended_at: active_break_ended_at,
          requested_relief: active_break_fully_relieved,
          worker_answer: nil,
          minimum_unpaid_meal_seconds: active_break.minimum_unpaid_meal_seconds,
          break_id: active_break.id
        )
      elsif active_break_id.present? || active_break_ended_at.present? || !active_break_fully_relieved.nil?
        return reject("no_active_break", "No active break is open on this shift; omit active break end details.", :active_shift)
      end

      latest_break_end = completed_breaks.map(&:ended_at).compact.max
      if latest_break_end && clocked_out_at < latest_break_end
        return reject("invalid_clock_out_time", "Recovered clock-out time cannot be earlier than the end of a recorded break.")
      end

      overlapping = TimekeepingShift.where(company_id: company_id, clock_subject_id: shift.clock_subject_id).where.not(id: shift.id)
        .overlapping_raw_or_effective_interval(shift.clocked_in_at, clocked_out_at)
        .includes(:punches)
        .order(:id)
        .first
      if overlapping
        return Rejection.new(code: "overlapping_shift", message: "This recovered clock-out overlaps an existing shift.",
          detail: :conflicting_shift, conflicting_shift: overlapping)
      end

      simulated_breaks = completed_breaks.dup
      if active_break
        simulated_breaks << TimekeepingBreak.new(
          id: active_break.id,
          minimum_unpaid_meal_seconds: active_break.minimum_unpaid_meal_seconds,
          break_type: active_break.break_type,
          status: "completed",
          started_at: active_break.started_at,
          ended_at: active_break_ended_at,
          duration_seconds: break_comp[:duration_seconds],
          fully_relieved: break_comp[:fully_relieved],
          paid: break_comp[:paid],
          qualifying_unpaid_meal: break_comp[:qualifying_unpaid_meal]
        )
      end

      Plan.new(
        shift: shift,
        clocked_out_at: clocked_out_at,
        active_break: active_break,
        active_break_ended_at: active_break_ended_at,
        break_rule: break_rule,
        break_relief: break_relief,
        break_comp: break_comp,
        completed_breaks: completed_breaks,
        simulated_breaks: simulated_breaks,
        out_calendar: ShiftClosure.calendar(company_id, clocked_out_at),
        computed: PolicyEvaluator.worked_seconds_for(
          clocked_in_at: shift.clocked_in_at,
          clocked_out_at: clocked_out_at,
          breaks: simulated_breaks
        )
      )
    end

    # The shift as it will be once closed, for exception checks before writing.
    def virtual_closed_shift(plan)
      shift = plan.shift
      TimekeepingShift.new(
        id: shift.id,
        clocked_in_at: shift.clocked_in_at,
        clocked_out_at: plan.clocked_out_at,
        clock_in_work_date: shift.clock_in_work_date,
        clock_out_work_date: plan.out_calendar[:work_date],
        workweek_started_on: shift.workweek_started_on,
        status: "completed",
        worked_seconds: plan.computed[:worked_seconds]
      )
    end

    # Ends the open break and closes the shift. review_channel is the
    # LongBreakRule channel hash (capture_channel plus actor or device).
    # Returns the long-break reviews it recorded.
    def apply!(plan, break_end_key:, review_key:, capture_channel:, review_channel:, recorded_at:)
      shift = plan.shift
      reviews = []
      if (brk = plan.active_break)
        comp = plan.break_comp
        brk.update!(
          status: "completed",
          ended_at: plan.active_break_ended_at,
          end_work_date: ShiftClosure.calendar(shift.company_id, plan.active_break_ended_at)[:work_date],
          duration_seconds: comp[:duration_seconds],
          fully_relieved: comp[:fully_relieved],
          paid: comp[:paid],
          qualifying_unpaid_meal: comp[:qualifying_unpaid_meal],
          end_action_key: break_end_key,
          end_capture_channel: capture_channel,
          **(plan.break_relief&.attributes || {})
        )
        if plan.break_rule&.dig(:long)
          reviews << LongBreakRule.record_review!(
            brk: brk,
            exception: plan.break_rule[:exception],
            recorded_at: recorded_at,
            client_action_key: review_key,
            channel: review_channel
          )
          shift.association(:shift_exceptions).reset
        end
      end

      shift.update!(
        status: "completed",
        clocked_out_at: plan.clocked_out_at,
        clock_out_work_date: plan.out_calendar[:work_date],
        worked_seconds: plan.computed[:worked_seconds],
        paid_break_seconds: plan.computed[:paid_break_seconds],
        unpaid_break_seconds: plan.computed[:unpaid_break_seconds]
      )
      reviews
    end

    def reject(code, message, detail = nil)
      Rejection.new(code: code, message: message, detail: detail)
    end
    private_class_method :reject
  end
end
