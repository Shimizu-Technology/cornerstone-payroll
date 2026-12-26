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

    MEAL_REQUIRED_THRESHOLD_SECONDS = 5 * 3600
    MEAL_WAIVER_MAX_WORKDAY_SECONDS = 6 * 3600
    SPLIT_SHIFT_MAX_SPAN_SECONDS = 14 * 3600
    SPLIT_SHIFT_WINDOW_SECONDS = 24 * 3600
    # An off-clock gap this long between shifts on different dates is a
    # night's rest: the next shift starts a new workday (split_workday_groups).
    SPLIT_SHIFT_REST_GAP_SECONDS = 8 * 3600
    # 19 GCA § 11106(d): a minor (under 18 on the work date) may not work more
    # than 4 continuous hours without an interval of at least 30 minutes.
    MINOR_AGE_YEARS = 18
    MINOR_BREAK_REQUIRED_THRESHOLD_SECONDS = 4 * 3600
    MINOR_BREAK_MIN_INTERVAL_SECONDS = 30 * 60
    # The meal the 5-hour rule asks for (22 GCA § 3107) is 30 minutes. Since
    # Dec 26, 2026 a shorter lunch is unpaid too, but it doesn't count as that
    # meal, so the missed-meal flag still fires.
    MEAL_PERIOD_SECONDS = 30 * 60
    CompensableTime = Data.define(:exact_seconds, :reported_seconds)
    NO_COMPENSABLE_TIME = CompensableTime.new(0r, 0r)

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

    def shift_compensable_rational_on_day(shift, work_date:, now:, breaks: nil)
      shift_compensable_time_on_day(shift, work_date: work_date, now: now, breaks: breaks).exact_seconds
    end

    # Keep exact Guam day slices for policy thresholds and preserve recorded
    # corrected seconds in the reporting slices.
    def shift_compensable_time_on_day(shift, work_date:, now:, breaks: nil)
      shift_end = shift.clocked_out_at || now
      return NO_COMPENSABLE_TIME if shift_end <= shift.clocked_in_at

      day_start, day_end = guam_day_bounds(work_date)
      clamped_start = [ shift.clocked_in_at, day_start ].max
      clamped_end = [ shift_end, day_end ].min
      return NO_COMPENSABLE_TIME if clamped_end <= clamped_start

      elapsed = clamped_end.to_r - clamped_start.to_r
      break_rows = breaks || loaded_or_fetched_breaks(shift)

      if shift.respond_to?(:corrected?) && shift.corrected?
        corrected_unpaid = shift.unpaid_break_seconds.to_i
        if clamped_start == shift.clocked_in_at && clamped_end == shift_end
          exact = [ elapsed - corrected_unpaid, 0r ].max
          return CompensableTime.new(exact, shift.worked_seconds.to_i)
        end

        shift_start_r = shift.clocked_in_at.to_r
        clamped_start_r = clamped_start.to_r
        clamped_end_r = clamped_end.to_r
        worked_at_start = clamped_start_r - shift_start_r
        worked_at_end = clamped_end_r - shift_start_r

        if corrected_unpaid.positive?
          matching_unpaid_breaks = matching_corrected_unpaid_breaks(shift, shift_end: shift_end, breaks: break_rows)
          if corrected_unpaid != matching_unpaid_breaks.sum { |brk| brk.duration_seconds.to_i }
            raise AmbiguousCrossDateAllocationError, AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE
          end

          # Anchor each stored deduction inside its original meal interval.
          matching_unpaid_breaks.each do |brk|
            meal_start_r = brk.started_at.to_r
            deduction_r = [ brk.duration_seconds.to_i.to_r, brk.ended_at.to_r - meal_start_r ].min
            worked_at_start -= (clamped_start_r - meal_start_r).clamp(0r, deduction_r)
            worked_at_end -= (clamped_end_r - meal_start_r).clamp(0r, deduction_r)
          end
        end
        # Round cumulative work at the boundaries only for the reported total.
        return CompensableTime.new(worked_at_end - worked_at_start, worked_at_end.round - worked_at_start.round)
      end

      unpaid = 0r
      break_rows.each do |brk|
        next unless brk.completed? && !brk.paid? && brk.started_at && brk.ended_at

        b_start = [ brk.started_at, clamped_start ].max
        b_end = [ brk.ended_at, clamped_end ].min
        unpaid += (b_end.to_r - b_start.to_r) if b_end > b_start
      end

      net = [ elapsed - unpaid, 0r ].max
      CompensableTime.new(net, net)
    end

    # Recorded qualifying meals plus a correction's real meal intervals (spec 8.13);
    # breaks those intervals replace never count.
    def matching_corrected_unpaid_breaks(shift, shift_end:, breaks:)
      (without_replaced_breaks(breaks, shift) + corrected_meal_interval_breaks(shift)).select do |brk|
        brk.completed? && !brk.paid? && brk.qualifying_unpaid_meal? && brk.started_at && brk.ended_at &&
          brk.started_at >= shift.clocked_in_at && brk.ended_at <= shift_end
      end
    end

    def replaced_break_ids(shift)
      shift.respond_to?(:replaced_break_ids) ? shift.replaced_break_ids : []
    end

    def without_replaced_breaks(breaks, shift)
      replaced = replaced_break_ids(shift)
      return breaks if replaced.empty?

      breaks.reject { |brk| brk.id.present? && replaced.include?(brk.id) }
    end

    def corrected_meal_interval_breaks(shift)
      shift.respond_to?(:corrected_unpaid_meal_breaks) ? shift.corrected_unpaid_meal_breaks : []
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
      workday_compensable_time(
        shifts: shifts, work_date: work_date, now: now, breaks_by_shift_key: breaks_by_shift_key
      ).exact_seconds
    end

    def workday_compensable_time(shifts:, work_date:, now:, breaks_by_shift_key:)
      exact = 0r
      reported = 0r
      unique_shifts(shifts).each do |row|
        override = breaks_by_shift_key[shift_identity_key(row)]
        slice = shift_compensable_time_on_day(row, work_date: work_date, now: now, breaks: override)
        exact += slice.exact_seconds
        reported += slice.reported_seconds
      end
      CompensableTime.new(exact, reported)
    end

    def workday_worked_seconds(shifts:, work_date:, now:, breaks_by_shift_key: {})
      workday_compensable_time(
        shifts: shifts,
        work_date: work_date,
        now: now,
        breaks_by_shift_key: breaks_by_shift_key
      ).reported_seconds.round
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
        day_time = workday_compensable_time(
          shifts: all_shifts,
          work_date: date,
          now: now,
          breaks_by_shift_key: overrides
        )
        day_rational = day_time.exact_seconds
        date_key = date.iso8601
        breakdown[date_key] = day_time.reported_seconds.round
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
        max_workday_seconds: breakdown.fetch(governing_date.iso8601, 0),
        governing_work_date: governing_date
      }
    end

    # Allocates regular, daily overtime, and weekly overtime hours across one
    # Guam workweek without pyramiding (earned overtime is counted once: hours
    # already classified as daily overtime never also count toward the weekly
    # regular-hour accumulator).
    def allocate_workweek_overtime(day_entries:, weekly_threshold_seconds:, daily_threshold_seconds: nil, exempt: false)
      exemption_flags = day_entries.map { |entry| entry.key?(:exempt) ? entry[:exempt] == true : exempt }.uniq
      if exemption_flags.size > 1
        raise ArgumentError, "mixed_exemption_workweek: cannot mix exempt and nonexempt days in one workweek allocation"
      end

      weekly_threshold_r = weekly_threshold_seconds.to_r
      daily_threshold_r = daily_threshold_seconds ? daily_threshold_seconds.to_r : nil

      cumulative_regular_exact = 0r
      days = {}
      ww_worked_total = 0
      ww_regular_total = 0
      ww_overtime_total = 0
      ww_daily_ot_total = 0
      ww_weekly_ot_total = 0
      ww_exact_overtime = false
      ww_exact_ot_total = 0r

      day_entries.sort_by { |e| e[:work_date] }.each do |entry|
        work_date = entry[:work_date]
        exact_sec = entry[:exact_seconds].to_r
        reported_sec = entry[:reported_seconds].round
        day_exempt = entry.key?(:exempt) ? entry[:exempt] == true : exempt

        if day_exempt
          reg_exact = exact_sec
          daily_ot_exact = 0r
          weekly_ot_exact = 0r
          ot_exact = 0r
        else
          if daily_threshold_r
            daily_reg_candidate = [ exact_sec, daily_threshold_r ].min
            daily_ot_exact = [ exact_sec - daily_threshold_r, 0r ].max
          else
            daily_reg_candidate = exact_sec
            daily_ot_exact = 0r
          end

          remaining_weekly_reg = [ weekly_threshold_r - cumulative_regular_exact, 0r ].max
          reg_exact = [ daily_reg_candidate, remaining_weekly_reg ].min
          weekly_ot_exact = [ daily_reg_candidate - reg_exact, 0r ].max
          ot_exact = daily_ot_exact + weekly_ot_exact
          cumulative_regular_exact += reg_exact
        end

        reported_ot = ot_exact.round.clamp(0, reported_sec)
        reported_daily_ot = daily_ot_exact.round.clamp(0, reported_ot)
        reported_weekly_ot = reported_ot - reported_daily_ot
        reported_reg = [ reported_sec - reported_ot, 0 ].max

        ww_worked_total += reported_sec
        ww_regular_total += reported_reg
        ww_overtime_total += reported_ot
        ww_daily_ot_total += reported_daily_ot
        ww_weekly_ot_total += reported_weekly_ot
        ww_exact_overtime ||= ot_exact.positive?
        ww_exact_ot_total += ot_exact

        days[work_date] = {
          worked_seconds: reported_sec,
          regular_seconds: reported_reg,
          overtime_seconds: reported_ot,
          daily_overtime_seconds: reported_daily_ot,
          weekly_overtime_seconds: reported_weekly_ot,
          exact_regular_seconds: reg_exact,
          exact_overtime_seconds: ot_exact,
          exact_daily_overtime_seconds: daily_ot_exact,
          exact_weekly_overtime_seconds: weekly_ot_exact,
          exact_overtime: ot_exact.positive?
        }
      end

      {
        days: days,
        worked_seconds: ww_worked_total,
        regular_seconds: ww_regular_total,
        overtime_seconds: ww_overtime_total,
        daily_overtime_seconds: ww_daily_ot_total,
        weekly_overtime_seconds: ww_weekly_ot_total,
        exact_overtime: ww_exact_overtime,
        exact_overtime_seconds: ww_exact_ot_total
      }
    end

    def split_shift_analysis(shift:, related_shifts:, now:)
      candidates = unique_shifts(related_shifts).reject { |other| same_shift?(other, shift) }
      shift_end = shift.clocked_out_at || now
      pairs = []
      best = nil
      workday_of = split_workday_groups([ shift ] + candidates, now: now)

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
        # § 3107(b) limits the spread of one workday's split shifts, so only
        # shifts in one workday pair (see split_workday_groups): Monday 9-5
        # then Tuesday 8-4 is two workdays, not a 31-hour split shift.
        next unless workday_of[shift_identity_key(first)] == workday_of[shift_identity_key(second)]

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

    # Numbers the worker's workdays across their shifts in start order. A
    # shift stays in the current workday when it starts on the Guam date the
    # workday started on, or when it starts less than
    # SPLIT_SHIFT_REST_GAP_SECONDS after the workday's latest clock-out (an
    # evening shift and the after-midnight shift that continues it). A
    # night's rest starts a new workday, so two ordinary days, or two nights,
    # never pair into one split shift. The workday keeps its starting date, so
    # an after-midnight continuation does not pull that next evening in too.
    # Only clock-outs extend the workday: an open shift has no end yet (a
    # forgotten clock-out would otherwise swallow every later day), and a
    # shift that is still running is the latest one, so nothing follows it.
    def split_workday_groups(shifts, now:)
      group = -1
      latest_end = nil
      group_date = nil
      unique_shifts(shifts).sort_by { |row| [ row.clocked_in_at, (row.clocked_out_at || now) ] }.each_with_object({}) do |row, groups|
        joins = group_date && (row.clock_in_work_date == group_date ||
          (latest_end && (row.clocked_in_at.to_r - latest_end.to_r) < SPLIT_SHIFT_REST_GAP_SECONDS))
        unless joins
          group += 1
          group_date = row.clock_in_work_date
          latest_end = nil
        end
        latest_end = [ latest_end, row.clocked_out_at ].compact.max if row.clocked_out_at
        groups[shift_identity_key(row)] = group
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

    # Under 18 on the Guam work date. The 18th birthday itself is an adult day;
    # a Feb 29 birthday turns 18 on Feb 28 of a common year (Date#years_since).
    def minor_on?(date_of_birth, work_date)
      date_of_birth.present? && work_date.present? && work_date < date_of_birth.years_since(MINOR_AGE_YEARS)
    end

    # Continuous work around one shift for the minors rule, from exact unrounded
    # instants. Off time is every break (any type, completed or still running)
    # plus the off-clock gaps between the worker's shifts; touching or
    # overlapping off time merges. Only a merged interval of 30+ minutes (or a
    # break still running) resets the clock, so a short break or a short gap
    # between shifts stays inside the continuous span. Breaks a correction
    # replaced never count; its recorded meal intervals do.
    def minor_continuous_work_analysis(shift:, breaks:, related_shifts:, now:)
      rows = unique_shifts([ shift ] + Array(related_shifts)).filter_map do |row|
        start_r = row.clocked_in_at.to_r
        end_r = (row.clocked_out_at || now).to_r
        next if end_r <= start_r

        row_breaks = same_shift?(row, shift) ? breaks : loaded_or_fetched_breaks(row)
        { start: start_r, end: end_r, target: same_shift?(row, shift), rests: minor_rest_intervals(row, row_breaks, start_r, end_r, now) }
      end.sort_by { |row| [ row[:start], row[:end] ] }
      target = rows.find { |row| row[:target] }
      return { spans: [], blocks: [] } unless target

      on_clock = merge_intervals(rows.map { |row| [ row[:start], row[:end], false ] })
      gaps = on_clock.each_cons(2).map { |a, b| [ a[1], b[0], false ] }
      off_time = merge_intervals(gaps + rows.flat_map { |row| row[:rests] })
      resets = off_time.select { |s, e, ongoing| ongoing || (e - s) >= MINOR_BREAK_MIN_INTERVAL_SECONDS }
      long_gaps = gaps.select { |s, e, _| (e - s) >= MINOR_BREAK_MIN_INTERVAL_SECONDS }

      overlapping = lambda do |intervals|
        intervals.select { |s, e| s < target[:end] && e > target[:start] }
      end
      {
        spans: overlapping.call(split_timeline(on_clock.first[0], on_clock.last[1], resets)),
        blocks: overlapping.call(split_timeline(on_clock.first[0], on_clock.last[1], long_gaps))
      }
    end

    # The longest run of work around this shift with no meal, from exact
    # instants: the worker's entries merged on one timeline, cut by every
    # off-clock gap of 30+ minutes and every unpaid meal of 30+ minutes (or an
    # unpaid meal still running). Shorter gaps and shorter unpaid lunches stay
    # inside the run but are not counted as worked time.
    def meal_continuous_work_rational(shift:, breaks:, related_shifts:, now:)
      rows = unique_shifts([ shift ] + Array(related_shifts)).filter_map do |row|
        start_r = row.clocked_in_at.to_r
        end_r = (row.clocked_out_at || now).to_r
        next if end_r <= start_r

        row_breaks = same_shift?(row, shift) ? breaks : loaded_or_fetched_breaks(row)
        meals = unpaid_meals_on_timeline(row, row_breaks, start_r, end_r, now)
        { start: start_r, end: end_r, target: same_shift?(row, shift), meals: meals.fetch(:full), short_meals: meals.fetch(:short) }
      end
      target = rows.find { |row| row[:target] }
      return 0r unless target

      on_clock = merge_intervals(rows.map { |row| [ row[:start], row[:end], false ] })
      long_gaps = on_clock.each_cons(2).map { |a, b| [ a[1], b[0], false ] }
        .select { |s, e, _| (e - s) >= MINOR_BREAK_MIN_INTERVAL_SECONDS }
      cuts = merge_intervals(long_gaps + rows.flat_map { |row| row[:meals] })
      short_meals = merge_intervals(rows.flat_map { |row| row[:short_meals] })
      covered = ->(intervals, s, e) { intervals.sum(0r) { |is, ie, _| [ [ ie, e ].min - [ is, s ].max, 0r ].max } }
      segments = split_timeline(on_clock.first[0], on_clock.last[1], cuts)
      segments.select { |s, e| s < target[:end] && e > target[:start] }
        .map { |s, e| covered.call(on_clock, s, e) - covered.call(short_meals, s, e) }.max || 0r
    end

    # Full meals (30+ minutes, or still running) reset the 5-hour clock; short
    # ones only come out of the worked time.
    def unpaid_meals_on_timeline(row, row_breaks, start_r, end_r, now)
      row_end = row.clocked_out_at || now
      on_shift = lambda do |from, to|
        from = [ from, start_r ].max
        to = [ to, end_r ].min
        [ from, to, false ] if to > from
      end
      if row.respond_to?(:corrected?) && row.corrected?
        meals = corrected_unpaid_meals(row, matching_corrected_unpaid_breaks(row, shift_end: row_end, breaks: row_breaks))
        return meals.transform_values do |list|
          list.filter_map { |brk, seconds| on_shift.call(brk.started_at.to_r, seconds ? brk.started_at.to_r + seconds : brk.ended_at.to_r) }
        end
      end

      full, short = row_breaks.filter_map do |brk|
        next if brk.respond_to?(:undone?) && brk.undone?
        next unless brk.started_at

        running = brk.respond_to?(:unpaid_meal?) && brk.unpaid_meal? && !brk.completed? && brk.ended_at.nil? && row.clocked_out_at.nil?
        next unless running || (brk.completed? && !brk.paid? && brk.qualifying_unpaid_meal? && brk.ended_at)

        interval = on_shift.call(brk.started_at.to_r, (brk.ended_at || now).to_r)
        [ interval, running ] if interval
      end.partition { |(from, to, _), running| running || (to - from) >= MEAL_PERIOD_SECONDS }
      { full: full.map(&:first), short: short.map(&:first) }
    end

    # On a corrected shift the correction's unpaid seconds are shared out over
    # the meals, in time order: full meals first, each only while the seconds
    # still cover all of it (two 30-minute lunches on a shift corrected down to
    # 30 unpaid minutes count as one), then whatever is left as unpaid time
    # that resets nothing. Returns [meal, seconds]; nil seconds is the whole meal.
    def corrected_unpaid_meals(row, meals)
      unpaid_left = row.unpaid_break_seconds.to_i
      full, rest = meals.sort_by(&:started_at).partition do |brk|
        next false unless meal_period?(brk) && brk.duration_seconds.to_i <= unpaid_left

        unpaid_left -= brk.duration_seconds.to_i
        true
      end
      short = rest.filter_map do |brk|
        seconds = [ brk.duration_seconds.to_i, unpaid_left ].min
        next unless seconds.positive?

        unpaid_left -= seconds
        [ brk, seconds ]
      end
      { full: full.map { |brk| [ brk, nil ] }, short: short }
    end

    def minor_rest_intervals(row, row_breaks, start_r, end_r, now)
      minor_rest_breaks(row, row_breaks, start_r, end_r).filter_map do |brk|
        next unless brk.started_at
        next if brk.respond_to?(:undone?) && brk.undone?

        ongoing = !brk.completed? && brk.ended_at.nil? && row.clocked_out_at.nil?
        next unless brk.completed? || ongoing

        b_start = [ brk.started_at.to_r, start_r ].max
        b_end = [ (brk.ended_at || now).to_r, end_r ].min
        [ b_start, b_end, ongoing ] if b_end > b_start
      end
    end

    # Breaks that relieved the worker. An on-duty meal, a meal the worker said
    # they worked through, or a finished meal with no relief answer is work
    # time, never rest; paid rest and a meal still running count. On a
    # corrected shift only the break time the correction kept counts: a
    # correction with no break time drops every recorded break; otherwise the
    # recorded breaks inside the corrected shift count in time order while the
    # corrected paid (rest) or unpaid (meal) seconds cover them, after paid
    # time spent on breaks that were work. So a lunch a manager marked paid or
    # shortened, or paid rest the correction dropped, stops resetting the
    # clock. The correction's own meal intervals always count.
    def minor_rest_breaks(row, row_breaks, start_r, end_r)
      return row_breaks.reject { |brk| minor_non_relieving_break?(brk) } unless row.respond_to?(:corrected?) && row.corrected?

      paid_left = row.paid_break_seconds.to_i
      unpaid_left = row.unpaid_break_seconds.to_i
      return [] if paid_left.zero? && unpaid_left.zero?

      intervals = corrected_meal_interval_breaks(row)
      unpaid_left -= intervals.sum { |brk| brk.duration_seconds.to_i }
      replaced = replaced_break_ids(row)
      recorded = row_breaks.select do |brk|
        !(brk.id.present? && replaced.include?(brk.id)) && brk.completed? && brk.started_at && brk.ended_at &&
          brk.started_at.to_r >= start_r && brk.ended_at.to_r <= end_r
      end
      working, relieving = recorded.partition { |brk| minor_non_relieving_break?(brk) }
      paid_left = [ paid_left - working.select(&:paid?).sum { |brk| brk.duration_seconds.to_i }, 0 ].max

      kept = relieving.sort_by(&:started_at).select do |brk|
        seconds = brk.duration_seconds.to_i
        if brk.paid?
          next false if seconds > paid_left

          paid_left -= seconds
        else
          next false if seconds > unpaid_left

          unpaid_left -= seconds
        end
        true
      end
      kept + intervals
    end

    def minor_non_relieving_break?(brk)
      (brk.respond_to?(:on_duty_meal?) && brk.on_duty_meal?) ||
        (brk.respond_to?(:fully_relieved) && brk.fully_relieved == false) ||
        (brk.respond_to?(:unpaid_meal?) && brk.unpaid_meal? && brk.completed? && brk.fully_relieved != true)
    end

    def merge_intervals(intervals)
      intervals.sort_by { |s, e, _| [ s, e ] }.each_with_object([]) do |(s, e, flag), merged|
        last = merged.last
        if last && s <= last[1]
          last[1] = [ last[1], e ].max
          last[2] ||= flag
        else
          merged << [ s, e, flag ]
        end
      end
    end

    def split_timeline(start_r, end_r, cuts)
      spans = []
      cursor = start_r
      cuts.each do |s, e, _|
        spans << [ cursor, s ] if s > cursor
        cursor = [ cursor, e ].max
      end
      spans << [ cursor, end_r ] if end_r > cursor
      spans
    end

    # A shift is a minor's when the worker is under 18 on the Guam date where a
    # continuous span starts or ends (or, with no spans, on any of its dates).
    def minor_break_summary(shift:, breaks:, related_shifts:, now:, date_of_birth:, dates:)
      not_minor = { "minor_rule_applies" => false, "minor_break_required" => false, "minor_break_missing" => false, "minor_longest_continuous_work_seconds" => nil }
      return not_minor if date_of_birth.blank?
      return not_minor unless ((dates.min - 1)..(dates.max + 1)).any? { |date| minor_on?(date_of_birth, date) }

      analysis = minor_continuous_work_analysis(shift: shift, breaks: breaks, related_shifts: related_shifts, now: now)
      minor_interval = lambda do |s, e|
        minor_on?(date_of_birth, PayrollBusinessClock.date_for(Time.at(s))) || minor_on?(date_of_birth, PayrollBusinessClock.date_for(Time.at(e)))
      end
      spans = analysis[:spans].select { |s, e| minor_interval.call(s, e) }
      blocks = analysis[:blocks].select { |s, e| minor_interval.call(s, e) }
      applies = analysis[:spans].empty? ? dates.any? { |date| minor_on?(date_of_birth, date) } : spans.any?
      return not_minor unless applies

      longest = spans.map { |s, e| e - s }.max || 0r
      {
        "minor_rule_applies" => true,
        "minor_break_required" => blocks.any? { |s, e| (e - s) > MINOR_BREAK_REQUIRED_THRESHOLD_SECONDS },
        "minor_break_missing" => longest > MINOR_BREAK_REQUIRED_THRESHOLD_SECONDS,
        "minor_longest_continuous_work_seconds" => longest.floor
      }
    end

    # date_of_birth and exempt default to the adult nonexempt rules, so callers
    # that pass neither (payroll projection and preview) keep their results.
    # exempt is the canonical confirmed-exempt flag (ShiftReview's work profile);
    # it lifts only the adult 5-hour meal flag (22 GCA § 3107(c) covers
    # nonexempt staff), never a minor's. The per-day workday_meal_waivers keep
    # the raw statutory day facts unchanged because payroll day fingerprints
    # hash them; the top-level meal_required carries the exemption.
    def shift_policy_summary(shift:, breaks:, exceptions:, related_shifts:, now:, extra_exceptions: nil, date_of_birth: nil, exempt: false)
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
        qualifying_meals = matching_corrected_unpaid_breaks(shift, shift_end: end_instant, breaks: breaks).select do |b|
          shift.unpaid_break_seconds.to_i >= b.duration_seconds.to_i && meal_period?(b)
        end
        qualifying_unpaid_meal_taken = qualifying_meals.any?
        on_duty_meal_taken = without_replaced_breaks(breaks, shift).any? do |b|
          b.completed? && b.on_duty_meal? &&
            b.started_at && b.ended_at &&
            b.started_at >= shift.clocked_in_at && b.ended_at <= end_instant
        end
      else
        qualifying_unpaid_meal_taken = breaks.any? { |b| b.completed? && b.qualifying_unpaid_meal? && meal_period?(b) }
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
          "worked_seconds" => workday_eval[:breakdown].fetch(date_key),
          "meal_required" => day_required,
          "meal_waiver_eligible" => day_eligible,
          "worker_reported" => worker_reported,
          "employer_attested" => employer_attested,
          "pending_employer_attestation" => pending_attestation,
          "effective" => effective
        }
      end

      day_states = workday_meal_waivers.values
      exempt_dates = workday_eval[:dates].select { |date| exempt == true && !minor_on?(date_of_birth, date) }
      # Every date must be exempt: an overnight shift into an exempt minor's
      # 18th birthday keeps its minor-day meal flag and never reads as exempt.
      meal_rule_exempt = workday_eval[:dates].any? && exempt_dates.size == workday_eval[:dates].size
      # The day's total opens the 5-hour meal rule; a missed meal also needs a
      # stretch of more than 5 hours worked in a row (this shift and the
      # worker's other entries) with no 30-minute meal and no 30-minute
      # off-clock gap between entries. A short entry next to a long one that
      # had its lunch is not a missed meal. The per-day facts above stay raw.
      meal_required = workday_eval[:dates].any? do |date|
        workday_meal_waivers.dig(date.iso8601, "meal_required") && !exempt_dates.include?(date)
      end
      meal_required &&= meal_continuous_work_rational(
        shift: shift, breaks: breaks, related_shifts: related_shifts, now: now
      ) > MEAL_REQUIRED_THRESHOLD_SECONDS
      minor_summary = minor_break_summary(
        shift: shift, breaks: breaks, related_shifts: related_shifts, now: now,
        date_of_birth: date_of_birth, dates: workday_eval[:dates]
      )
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
        "meal_rule_exempt" => meal_rule_exempt,
        **minor_summary,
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

    def meal_period?(brk)
      brk.duration_seconds.to_i >= MEAL_PERIOD_SECONDS
    end

    def loaded_or_fetched_breaks(shift)
      return [] unless shift.respond_to?(:breaks)
      return shift.association(:breaks).target.reject(&:undone?) if shift.association(:breaks).loaded?
      return [] if shift.new_record?

      shift.breaks.not_undone.to_a
    end

    def loaded_or_fetched_exceptions(shift)
      return [] unless shift.respond_to?(:shift_exceptions)
      return shift.association(:shift_exceptions).target if shift.association(:shift_exceptions).loaded?
      return [] if shift.new_record?

      shift.shift_exceptions.includes(:actor_user, :kiosk_device).to_a
    end

    def unique_shifts(shifts)
      seen = {}
      shifts.each_with_object([]) do |row, result|
        next unless row
        next if row.respond_to?(:undone?) && row.undone?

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
