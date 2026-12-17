# frozen_string_literal: true

module Timekeeping
  # Closes an open shift at a chosen instant when someone other than the
  # worker ends it: the 12-hour automatic close (StuckShifts) and a reviewer's
  # staff-assisted clock-out (StaffAssistedEntry#clock_out!). An open break
  # ends at the same instant with relief unknown, so it counts as paid work.
  #
  # The caller holds the worker's TimekeepingClockSubject and the shift FOR
  # UPDATE, so a worker clock-out and this close can't both complete it.
  module ShiftClosure
    module_function

    # The earliest instant the shift can close: after its clock-in, the start
    # of an open break, the end of every completed break and its latest work
    # category switch (p3.02), so no recorded switch falls after the close.
    def earliest_close_at(shift)
      breaks = shift.breaks.where(company_id: shift.company_id).to_a
      [ shift.clocked_in_at, *breaks.map(&:started_at), *breaks.filter_map(&:ended_at), latest_switch_at(shift) ].compact.max
    end

    def latest_switch_at(shift)
      TimekeepingWorkCategorySwitch.where(company_id: shift.company_id, shift_id: shift.id).maximum(:switched_at)
    end

    # Another shift of the worker's in [clocked_in_at, clocked_out_at), raw or
    # after a correction, or nil.
    def overlapping_shift(shift, clocked_out_at)
      TimekeepingShift.where(company_id: shift.company_id, clock_subject_id: shift.clock_subject_id).where.not(id: shift.id)
        .overlapping_raw_or_effective_interval(shift.clocked_in_at, clocked_out_at).order(:id).first
    end

    # Returns the break it ended (or nil) and the clock-out calendar.
    def close!(shift:, clocked_out_at:, break_end_key:)
      active_break = shift.breaks.where(company_id: shift.company_id).active.lock("FOR UPDATE").first
      if active_break
        comp = TimekeepingBreak.evaluate_compensation(
          minimum_unpaid_meal_seconds: active_break.minimum_unpaid_meal_seconds,
          break_type: active_break.break_type, started_at: active_break.started_at, ended_at: clocked_out_at, fully_relieved: nil
        )
        active_break.update!(
          status: "completed",
          ended_at: clocked_out_at,
          end_work_date: calendar(shift.company_id, clocked_out_at)[:work_date],
          duration_seconds: comp[:duration_seconds],
          fully_relieved: comp[:fully_relieved],
          paid: comp[:paid],
          qualifying_unpaid_meal: comp[:qualifying_unpaid_meal],
          end_action_key: break_end_key
        )
      end

      completed = shift.breaks.where(company_id: shift.company_id).completed.chronological.to_a
      computed = Timekeeping::PolicyEvaluator.worked_seconds_for(clocked_in_at: shift.clocked_in_at, clocked_out_at: clocked_out_at, breaks: completed)
      out_calendar = calendar(shift.company_id, clocked_out_at)
      shift.update!(
        status: "completed",
        clocked_out_at: clocked_out_at,
        clock_out_work_date: out_calendar[:work_date],
        worked_seconds: computed[:worked_seconds],
        paid_break_seconds: computed[:paid_break_seconds],
        unpaid_break_seconds: computed[:unpaid_break_seconds]
      )
      shift.association(:breaks).reset
      { closed_break: active_break, calendar: out_calendar }
    end

    def calendar(company_id, instant)
      work_date = PayrollBusinessClock.date_for(instant)
      start_weekday = CompanyWorkweek.for_date(company_id, work_date)&.starts_on_weekday || 0
      {
        timezone: PayrollBusinessClock::TIME_ZONE,
        work_date: work_date,
        workweek_started_on: work_date - ((work_date.wday - start_weekday) % 7)
      }
    end
  end
end
