# frozen_string_literal: true

module Timekeeping
  # Evaluates Guam / FLSA timekeeping capture policies (breaks, meal waivers,
  # and 14-hour split-shift spans) from append-only shift/break/exception evidence.
  # Supplies capture/evidence and totals only (no wage payout calculation).
  module PolicyEvaluator
    class AmbiguousCrossDateAllocationError < StandardError; end

    AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE =
      "A cross-date corrected shift has an unpaid break deduction that does not match recorded qualifying unpaid meal intervals. " \
      "Review and reconcile the cross-date unpaid break deduction before continuing."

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

      break_rows = breaks || loaded_or_fetched_breaks(shift)
      worked_seconds_for(clocked_in_at: shift.clocked_in_at, clocked_out_at: end_instant, breaks: break_rows)[:worked_seconds]
    end

    def guam_day_bounds(work_date)
      zone = Time.find_zone!(PayrollBusinessClock::TIME_ZONE)
      day_start = zone.local(work_date.year, work_date.month, work_date.day, 0, 0, 0).utc
      [ day_start, day_start + 1.day ]
    end

    # Exact compensable seconds (as Rational) that a single shift contributes to a
    # specific Pacific/Guam calendar workday [00:00, 24:00 ChST), splitting both the
    # shift span and any qualifying unpaid meal (non-work) intervals across midnight.
    def shift_compensable_rational_on_day(shift, work_date:, now:, breaks: nil)
      shift_end = shift.clocked_out_at || now
      return 0r if shift_end <= shift.clocked_in_at

      day_start, day_end = guam_day_bounds(work_date)
      clamped_start = [ shift.clocked_in_at, day_start ].max
      clamped_end = [ shift_end, day_end ].min
      return 0r if clamped_end <= clamped_start

      elapsed = clamped_end.to_r - clamped_start.to_r
      break_rows = breaks || loaded_or_fetched_breaks(shift)

      if shift.respond_to?(:corrected?) && shift.corrected?
        corrected_worked = shift.worked_seconds.to_i
        return 0r if corrected_worked <= 0
        return corrected_worked.to_r if clamped_start == shift.clocked_in_at && clamped_end == shift_end

        # Cross-date corrected shifts allocate exact Rational interval boundaries
        # across Pacific/Guam calendar dates and workweeks and round once per
        # reporting policy. Stored corrected_worked_seconds uses rounded integer
        # seconds, so exact Rational sums may differ from stored integer seconds
        # by < 1s when timestamps have sub-second precision.
        corrected_unpaid = shift.unpaid_break_seconds.to_i
        # When the correction explicitly sets unpaid break seconds to 0 (e.g.
        # restoring an interrupted meal as paid), never deduct historic meals.
        return elapsed if corrected_unpaid <= 0

        matching_unpaid_breaks = matching_corrected_unpaid_breaks(shift, shift_end: shift_end, breaks: break_rows)
        matching_unpaid_total = matching_unpaid_breaks.sum { |b| b.duration_seconds.to_i }
        if corrected_unpaid != matching_unpaid_total
          raise AmbiguousCrossDateAllocationError, AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE
        end

        # Place each authoritative stored whole-second deduction strictly inside
        # that meal's own recorded interval, anchored deterministically at
        # brk.started_at (leaving any sub-second floor residue at the end of the
        # meal rather than spreading debt into paid intervals). This guarantees
        # cross-date Guam day/workweek slices conserve stored corrected_worked_seconds
        # at reporting precision even when multiple meals have fractional seconds.
        unpaid = 0r
        clamped_start_r = clamped_start.to_r
        clamped_end_r = clamped_end.to_r
        matching_unpaid_breaks.each do |brk|
          deduction_r = brk.duration_seconds.to_i.to_r
          next unless deduction_r.positive?

          meal_start_r = brk.started_at.to_r
          meal_end_r = [ meal_start_r + deduction_r, brk.ended_at.to_r ].min
          b_start = [ meal_start_r, clamped_start_r ].max
          b_end = [ meal_end_r, clamped_end_r ].min
          unpaid += (b_end - b_start) if b_end > b_start
        end
        net = elapsed - unpaid
        return net.positive? ? net : 0r
      end

      unpaid = 0r
      break_rows.each do |brk|
        next unless brk.completed? && !brk.paid? && brk.started_at && brk.ended_at

        b_start = [ brk.started_at, clamped_start ].max
        b_end = [ brk.ended_at, clamped_end ].min
        unpaid += (b_end.to_r - b_start.to_r) if b_end > b_start
      end

      net = elapsed - unpaid
      net.positive? ? net : 0r
    end

    def matching_corrected_unpaid_breaks(shift, shift_end:, breaks:)
      breaks.select do |brk|
        brk.completed? && !brk.paid? && brk.qualifying_unpaid_meal? && brk.started_at && brk.ended_at &&
          brk.started_at >= shift.clocked_in_at && brk.ended_at <= shift_end
      end
    end

    def affected_work_dates(shift, now:, breaks: nil)
      start_date = shift.clock_in_work_date
      end_instant = shift.clocked_out_at || now
      end_date = shift.clock_out_work_date || PayrollBusinessClock.date_for(end_instant)
      return [ start_date ] if end_date <= start_date

      dates = (start_date..end_date).select do |date|
        shift_compensable_rational_on_day(shift, work_date: date, now: now, breaks: breaks).positive?
      end
      dates.any? ? dates : [ start_date ]
    end

    def workday_worked_rational(shifts:, work_date:, now:, breaks_by_shift_key: {})
      unique_shifts(shifts).sum(0r) do |row|
        override = breaks_by_shift_key[shift_identity_key(row)]
        shift_compensable_rational_on_day(row, work_date: work_date, now: now, breaks: override)
      end
    end

    def workday_worked_seconds(shifts:, work_date:, now:, breaks_by_shift_key: {})
      workday_worked_rational(
        shifts: shifts,
        work_date: work_date,
        now: now,
        breaks_by_shift_key: breaks_by_shift_key
      ).round
    end

    def workday_evaluation_for_shift(shift:, related_shifts:, now:, breaks: nil)
      all_shifts = unique_shifts(Array(related_shifts) + [ shift ])
      overrides = breaks ? { shift_identity_key(shift) => breaks } : {}
      dates = affected_work_dates(shift, now: now, breaks: breaks)

      breakdown = {}
      rationals = {}
      max_rational = 0r
      governing_date = shift.clock_in_work_date

      dates.each do |date|
        day_rational = workday_worked_rational(
          shifts: all_shifts,
          work_date: date,
          now: now,
          breaks_by_shift_key: overrides
        )
        date_key = date.iso8601
        breakdown[date_key] = day_rational.round
        rationals[date_key] = day_rational
        if day_rational >= max_rational
          max_rational = day_rational
          governing_date = date
        end
      end

      {
        dates: dates,
        breakdown: breakdown,
        rationals: rationals,
        max_workday_rational: max_rational,
        max_workday_seconds: max_rational.round,
        governing_work_date: governing_date
      }
    end

    def split_shift_analysis(shift:, related_shifts:, now:)
      candidates = unique_shifts(related_shifts).reject { |other| same_shift?(other, shift) }
      shift_end = shift.clocked_out_at || now
      pairs = []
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
        next unless (second.clocked_in_at.to_r - first.clocked_in_at.to_r) < SPLIT_SHIFT_WINDOW_SECONDS

        span_rational = second_end.to_r - first.clocked_in_at.to_r
        span_seconds = span_rational.round
        first_date = first.clock_in_work_date
        second_end_date = second.clock_out_work_date || PayrollBusinessClock.date_for(second_end)
        overnight = second_end_date > first_date
        exceeds = span_rational > SPLIT_SHIFT_MAX_SPAN_SECONDS
        completed_pair = first.completed? && second.completed? &&
          first.clocked_out_at.present? && second.clocked_out_at.present?

        pair = {
          related_shift: other,
          related_shift_id: other.id,
          first_shift: first,
          second_shift: second,
          span_seconds: span_seconds,
          span_rational: span_rational,
          exceeds_14_hours: exceeds,
          completed_pair: completed_pair,
          overnight: overnight
        }
        pairs << pair

        if best.nil? || span_rational > best[:span_rational]
          best = pair
        end
      end

      exceeding_pairs = pairs.select { |pair| pair[:exceeds_14_hours] }
      exceeding_completed_pairs = exceeding_pairs.select { |pair| pair[:completed_pair] }

      if best
        {
          split_shift_detected: true,
          split_shift_span_seconds: best[:span_seconds],
          split_shift_exceeds_14_hours: exceeding_pairs.any?,
          overnight_split_shift: best[:overnight],
          related_shift_id: best[:related_shift_id],
          best_pair: best,
          pairs: pairs,
          exceeding_pairs: exceeding_pairs,
          exceeding_completed_pairs: exceeding_completed_pairs
        }
      else
        {
          split_shift_detected: false,
          split_shift_span_seconds: nil,
          split_shift_exceeds_14_hours: false,
          overnight_split_shift: false,
          related_shift_id: nil,
          best_pair: nil,
          pairs: [],
          exceeding_pairs: [],
          exceeding_completed_pairs: []
        }
      end
    end

    def split_pair_metadata(pair)
      {
        "related_shift_id" => pair[:related_shift].id&.to_s,
        "originating_shift_id" => pair[:first_shift].id&.to_s,
        "originating_shift_clocked_in_at" => pair[:first_shift].clocked_in_at.utc.iso8601(6),
        "originating_shift_clocked_out_at" => pair[:first_shift].clocked_out_at&.utc&.iso8601(6),
        "paired_shift_id" => pair[:second_shift].id&.to_s,
        "paired_shift_clocked_in_at" => pair[:second_shift].clocked_in_at.utc.iso8601(6),
        "paired_shift_clocked_out_at" => pair[:second_shift].clocked_out_at&.utc&.iso8601(6),
        "split_shift_span_seconds" => pair[:span_seconds],
        "overnight_split_shift" => pair[:overnight]
      }
    end

    # Matches an exception strictly to a specific qualifying >14h split-work span
    # and its immutable originating/paired shift evidence (symmetrically on either
    # side of the pair), so an unrelated recovered shift never inherits an earlier
    # approval and employer attestation never binds a provisional open-shift span.
    def exception_matches_split_pair?(exc, pair:)
      return false unless exc.exception_type == "split_shift_emergency" && exc.extraordinary_emergency?
      return false unless pair[:exceeds_14_hours]
      return false unless exc.shift_id.present? && exc.related_shift_id.present?
      return false unless pair[:first_shift].id.present? && pair[:second_shift].id.present?

      pair_ids = [ pair[:first_shift].id, pair[:second_shift].id ].sort
      exc_ids = [ exc.shift_id, exc.related_shift_id ].sort
      return false unless exc_ids == pair_ids

      meta = exc.metadata || {}
      return false unless meta["originating_shift_id"].to_s == pair[:first_shift].id.to_s &&
        meta["originating_shift_clocked_in_at"].to_s == pair[:first_shift].clocked_in_at.utc.iso8601(6) &&
        meta["paired_shift_id"].to_s == pair[:second_shift].id.to_s &&
        meta["paired_shift_clocked_in_at"].to_s == pair[:second_shift].clocked_in_at.utc.iso8601(6)

      if exc.employer_attestation?
        return false unless pair[:completed_pair]
        return false unless meta["originating_shift_clocked_out_at"].to_s == pair[:first_shift].clocked_out_at.utc.iso8601(6) &&
          meta["paired_shift_clocked_out_at"].to_s == pair[:second_shift].clocked_out_at.utc.iso8601(6)
      else
        if meta["originating_shift_clocked_out_at"].present?
          return false unless pair[:first_shift].clocked_out_at.present? &&
            meta["originating_shift_clocked_out_at"].to_s == pair[:first_shift].clocked_out_at.utc.iso8601(6)
        end
        if meta["paired_shift_clocked_out_at"].present?
          return false unless pair[:second_shift].clocked_out_at.present? &&
            meta["paired_shift_clocked_out_at"].to_s == pair[:second_shift].clocked_out_at.utc.iso8601(6)
        end
      end

      true
    end

    def applicable_exceptions_for_shift(shift:, own_exceptions:, related_shifts:, affected_dates:, split_pairs:, extra_exceptions: nil)
      date_set = affected_dates.each_with_object({}) { |d, acc| acc[d] = true }
      pair_id_sets = split_pairs.map do |pair|
        [ pair[:first_shift].id, pair[:second_shift].id ].compact.sort
      end.select { |ids| ids.length == 2 }.uniq

      collected = Array(own_exceptions).dup
      unique_shifts(related_shifts).each do |other|
        next if same_shift?(other, shift)

        loaded_or_fetched_exceptions(other).each do |exc|
          if exc.exception_type == "meal_waiver"
            collected << exc if date_set[exc.work_date]
          elsif exc.exception_type == "split_shift_emergency" && exc.shift_id.present? && exc.related_shift_id.present?
            exc_pair = [ exc.shift_id, exc.related_shift_id ].sort
            collected << exc if pair_id_sets.include?(exc_pair)
          end
        end
      end

      Array(extra_exceptions).each do |exc|
        if exc.exception_type == "meal_waiver"
          collected << exc if date_set[exc.work_date]
        elsif exc.exception_type == "split_shift_emergency" && exc.shift_id.present? && exc.related_shift_id.present?
          exc_pair = [ exc.shift_id, exc.related_shift_id ].sort
          collected << exc if pair_id_sets.include?(exc_pair)
        end
      end

      seen = {}
      collected.each_with_object([]) do |exc, list|
        key = exc.id.present? ? [ :id, exc.id ] : [ :obj, exc.object_id ]
        next if seen[key]

        seen[key] = true
        list << exc
      end.sort_by { |row| [ row.recorded_at || Time.at(0), row.id.to_i ] }
    end

    def shift_policy_summary(shift:, breaks:, exceptions:, related_shifts:, now:, extra_exceptions: nil)
      totals = break_totals(breaks)
      end_instant = shift.clocked_out_at || now
      elapsed_seconds = end_instant >= shift.clocked_in_at ? TimekeepingShift.rounded_interval_seconds(shift.clocked_in_at, end_instant) : 0

      workday_eval = workday_evaluation_for_shift(
        shift: shift,
        related_shifts: related_shifts,
        now: now,
        breaks: breaks
      )
      split = split_shift_analysis(shift: shift, related_shifts: related_shifts, now: now)
      applicable_exceptions = applicable_exceptions_for_shift(
        shift: shift,
        own_exceptions: exceptions,
        related_shifts: related_shifts,
        affected_dates: workday_eval[:dates],
        split_pairs: split[:pairs],
        extra_exceptions: extra_exceptions
      )

      day_worked = workday_eval[:max_workday_seconds]
      if shift.respond_to?(:corrected?) && shift.corrected?
        qualifying_meals = breaks.select do |b|
          b.completed? && b.qualifying_unpaid_meal? &&
            b.started_at && b.ended_at &&
            b.started_at >= shift.clocked_in_at && b.ended_at <= end_instant &&
            shift.unpaid_break_seconds.to_i >= b.duration_seconds.to_i
        end
        qualifying_unpaid_meal_taken = qualifying_meals.any?
        on_duty_meal_taken = breaks.any? do |b|
          b.completed? && b.on_duty_meal? &&
            b.started_at && b.ended_at &&
            b.started_at >= shift.clocked_in_at && b.ended_at <= end_instant
        end
      else
        qualifying_unpaid_meal_taken = totals.fetch("qualifying_unpaid_meal_count").positive?
        on_duty_meal_taken = breaks.any? { |b| b.completed? && b.on_duty_meal? }
      end

      workday_meal_waivers = {}
      workday_eval[:dates].each do |date|
        date_key = date.iso8601
        day_rational = workday_eval[:rationals].fetch(date_key)
        day_required = day_rational > MEAL_REQUIRED_THRESHOLD_SECONDS
        day_eligible = day_rational <= MEAL_WAIVER_MAX_WORKDAY_SECONDS
        day_waivers = applicable_exceptions.select { |e| e.exception_type == "meal_waiver" && e.work_date == date }
        worker_reported = day_waivers.any? { |e| e.worker_report? && e.worker_consented? }
        employer_attested = day_waivers.any? { |e| e.employer_attestation? && e.employer_consented? }
        pending_attestation = worker_reported && !employer_attested
        effective = worker_reported && employer_attested && day_eligible

        workday_meal_waivers[date_key] = {
          "work_date" => date_key,
          "worked_seconds" => day_rational.round,
          "meal_required" => day_required,
          "meal_waiver_eligible" => day_eligible,
          "worker_reported" => worker_reported,
          "employer_attested" => employer_attested,
          "pending_employer_attestation" => pending_attestation,
          "effective" => effective
        }
      end

      day_states = workday_meal_waivers.values
      meal_required = day_states.any? { |s| s["meal_required"] }
      meal_waiver_eligible = day_states.any? { |s| s["meal_waiver_eligible"] }
      worker_meal_waiver_recorded = day_states.any? { |s| s["worker_reported"] }
      employer_meal_waiver_attested = day_states.any? { |s| s["employer_attested"] }
      meal_waiver_recorded = worker_meal_waiver_recorded || employer_meal_waiver_attested
      meal_waiver_pending_employer_attestation = day_states.any? { |s| s["pending_employer_attestation"] }
      meal_waiver_effective = day_states.any? { |s| s["effective"] }

      exceeding = split[:exceeding_pairs]
      if exceeding.any?
        split_emergency_recorded = exceeding.all? do |pair|
          applicable_exceptions.any? { |e| exception_matches_split_pair?(e, pair: pair) }
        end
        split_emergency_approved = exceeding.all? do |pair|
          pair[:completed_pair] && applicable_exceptions.any? do |e|
            e.employer_attestation? && exception_matches_split_pair?(e, pair: pair)
          end
        end
        split_emergency_pending_approval = split_emergency_recorded && !split_emergency_approved
      else
        split_emergency_recorded = false
        split_emergency_approved = false
        split_emergency_pending_approval = false
      end

      {
        "elapsed_seconds" => elapsed_seconds,
        "workday_worked_seconds" => day_worked,
        "workday_worked_breakdown" => workday_eval[:breakdown],
        "workday_meal_waivers" => workday_meal_waivers,
        "qualifying_unpaid_meal_taken" => qualifying_unpaid_meal_taken,
        "on_duty_meal_taken" => on_duty_meal_taken,
        "meal_required" => meal_required,
        "meal_waiver_eligible" => meal_waiver_eligible,
        "meal_waiver_recorded" => meal_waiver_recorded,
        "meal_waiver_employer_attested" => employer_meal_waiver_attested,
        "meal_waiver_pending_employer_attestation" => meal_waiver_pending_employer_attestation,
        "meal_waiver_effective" => meal_waiver_effective,
        "split_shift_detected" => split[:split_shift_detected],
        "split_shift_span_seconds" => split[:split_shift_span_seconds],
        "split_shift_exceeds_14_hours" => split[:split_shift_exceeds_14_hours],
        "overnight_split_shift" => split[:overnight_split_shift],
        "split_shift_emergency_recorded" => split_emergency_recorded,
        "split_shift_emergency_approved" => split_emergency_approved,
        "split_shift_emergency_pending_approval" => split_emergency_pending_approval,
        "split_shift_emergency_effective" => split_emergency_approved
      }
    end

    def loaded_or_fetched_breaks(shift)
      return [] unless shift.respond_to?(:breaks)
      return shift.association(:breaks).target if shift.association(:breaks).loaded?
      return [] if shift.new_record?

      shift.breaks.to_a
    end

    def loaded_or_fetched_exceptions(shift)
      return [] unless shift.respond_to?(:shift_exceptions)
      return shift.association(:shift_exceptions).target if shift.association(:shift_exceptions).loaded?
      return [] if shift.new_record?

      shift.shift_exceptions.includes(:actor_user).to_a
    end

    def unique_shifts(shifts)
      seen = {}
      shifts.each_with_object([]) do |row, result|
        next unless row

        key = shift_identity_key(row)
        next if seen[key]

        seen[key] = true
        result << row
      end
    end

    def shift_identity_key(shift)
      shift.id.present? ? [ :id, shift.id ] : [ :obj, shift.object_id ]
    end

    def same_shift?(a, b)
      return true if a.equal?(b)

      a.id.present? && b.id.present? && a.id == b.id
    end
  end
end
