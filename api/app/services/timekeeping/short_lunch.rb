# frozen_string_literal: true

module Timekeeping
  # The manager's note on a short unpaid lunch (Dec 26, 2026). Since every
  # completed lunch is unpaid at any length, a lunch under 20 minutes may
  # really have been a short rest break, which federal rules generally count
  # as paid time (29 CFR 785.18). The note tells the manager, who can mark the
  # lunch paid with the existing "Mark lunch paid (worked)" action.
  #
  # Information only: nothing here feeds pay, overtime, approval blocks,
  # automatic approval, payroll day fingerprints, source digests or hours
  # export fingerprints. Only manager review surfaces call it (team view, time
  # review, hours report); the phone and kiosk APIs never do.
  #
  # A lunch is flagged when it is a completed, unpaid, qualifying unpaid_meal
  # whose exact elapsed time is under THRESHOLD_SECONDS (19:59 is flagged,
  # 20:00 isn't), on a shift that has ended (a lunch can only be marked paid
  # after clock-out), unless:
  #   - a manager marked it paid (the correction's worked_meal_break_ids),
  #   - the worker reported working through it (meal_interruption_report), or
  #   - a correction replaced it or no longer counts it as unpaid time.
  # A break recorded before Dec 26, 2026 under the 30-minute minimum is paid,
  # so it is never flagged.
  module ShortLunch
    # The same for every client.
    THRESHOLD_SECONDS = 20 * 60

    module_function

    # shift: the effective shift (ShiftReview.effective_shift_proxy_for), so a
    # corrected shift is judged on what its latest correction kept.
    # breaks / exceptions: the shift's not-undone breaks and its exceptions.
    # Returns one hash per flagged lunch, in time order; duration_seconds is
    # the unpaid time it still counts, in whole seconds.
    def for_shift(shift, breaks:, exceptions:)
      return [] unless shift.completed?

      reported = exceptions.select { |exc| exc.exception_type == TimekeepingShiftException::MEAL_INTERRUPTION_REPORT }
        .map { |exc| exc.metadata.to_h["break_id"].to_s }.to_set

      kept_unpaid_lunches(shift, breaks).filter_map do |brk, unpaid_seconds|
        next if brk.id.nil? || reported.include?(brk.id.to_s)
        next unless unpaid_seconds < THRESHOLD_SECONDS

        {
          "break_id" => brk.id.to_s,
          "shift_id" => brk.shift_id.to_s,
          "work_date" => brk.start_work_date.iso8601,
          "label" => brk.break_type_label.presence || "Lunch",
          "started_at" => brk.started_at.utc.iso8601,
          "ended_at" => brk.ended_at.utc.iso8601,
          "duration_seconds" => unpaid_seconds.floor
        }
      end
    end

    # For many shifts at once: shifts need breaks, corrections and
    # shift_exceptions preloaded. Returns { shift_id => [lunch, ...] } for
    # shifts with at least one flagged lunch.
    def by_shift_id(shifts)
      shifts.each_with_object({}) do |shift, result|
        breaks = shift.breaks.reject(&:undone?)
        effective = ShiftReview.effective_shift_proxy_for(shift, breaks: breaks)
        lunches = for_shift(effective, breaks: breaks, exceptions: shift.shift_exceptions.to_a)
        result[shift.id] = lunches if lunches.any?
      end
    end

    # [break, unpaid seconds] for each recorded lunch the shift still counts
    # as unpaid. Unpaid seconds are exact elapsed time (a rational) on a
    # recorded shift; on a corrected one, the seconds the correction still
    # deducts for it (PolicyEvaluator shares them out in time order).
    def kept_unpaid_lunches(shift, breaks)
      if shift.respond_to?(:corrected?) && shift.corrected?
        shift_end = shift.clocked_out_at || shift.clocked_in_at
        meals = PolicyEvaluator.matching_corrected_unpaid_breaks(shift, shift_end: shift_end, breaks: breaks)
        shared = PolicyEvaluator.corrected_unpaid_meals(shift, meals)
        shared.fetch(:full).map { |brk, _| [ brk, elapsed(brk) ] } +
          shared.fetch(:short).map { |brk, seconds| [ brk, [ elapsed(brk), seconds.to_r ].min ] }
      else
        breaks.filter_map do |brk|
          next unless brk.completed? && brk.unpaid_meal? && !brk.paid? && brk.qualifying_unpaid_meal? &&
            brk.started_at && brk.ended_at

          [ brk, elapsed(brk) ]
        end
      end.select { |brk, _| brk.unpaid_meal? }.sort_by { |brk, _| [ brk.started_at, brk.id.to_i ] }
    end

    def elapsed(brk)
      brk.ended_at.to_r - brk.started_at.to_r
    end
  end
end
