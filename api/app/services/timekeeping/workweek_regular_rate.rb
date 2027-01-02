# frozen_string_literal: true

require "bigdecimal/util"

module Timekeeping
  # Pure workweek pricing under 29 CFR 778.115 (weighted average regular rate)
  # and the per-rate apportionment of a day's regular and overtime seconds.
  #
  # Nothing calls this yet. It is step 1a of
  # docs/design/CORRECTIVE_PAYCHECK_MULTI_RATE_2026-12-21.md §13: the same
  # arithmetic NativeHoursWorksheetPreview runs today in its private
  # #split_seconds, per-rate apportionment, #build_rate_segments and
  # #build_workweek_rate_calculations, lifted out so a corrective paycheck
  # can reprice a workweek from persisted per-day segments. Step 1c moves the
  # preview onto it. Until then the parity hook
  # (spec/support/workweek_regular_rate_parity.rb, which runs on the preview
  # and apply specs) holds every method here to the preview's output, to the
  # cent and to the second; spec/services/timekeeping/workweek_regular_rate_spec.rb
  # pins the design's worked examples.
  #
  # Every method is a pure function of its arguments: no database reads, no
  # clock, no state. Money stays Rational until the one rounding step the
  # preview does (`to_d(12).round(2)`), so results match it exactly.
  #
  # A resolved entry (one rate's share of one day) is a Hash:
  #   work_date:, workweek_started_on:, in_period:, rate: (BigDecimal),
  #   label:, employee_wage_rate_id:, worked_seconds:, regular_seconds:,
  #   overtime_seconds:
  # Other keys (the preview adds work_profile:) are carried and ignored.
  #
  # Step 1c/2/3 notes. These behaviors match the preview today and are kept
  # on purpose so parity holds; a later step decides each:
  # - #decode_exact_seconds accepts a negative value ("-5/2"). Step 2 or 3
  #   should refuse negative exact_seconds read back from persisted segments.
  # - With contractor: true, #price_workweek labels a mixed workweek
  #   "contractor_straight_time" but still adds the overtime premium on any
  #   overtime seconds it is given (and a single-rate contractor week is
  #   labeled "single_rate"). Contractor days are exempt in the allocator, so
  #   the preview never passes them overtime; a step-3 caller must not either.
  # - #rate_segments lists "dates" once per entry, with no uniq. Today the
  #   preview has one entry per rate per day, so no date repeats. Step 2 keeps
  #   one entry per (rate, category), so a day with two categories at one
  #   rate would list its date twice.
  # - Straight time, premium and regular pay are each rounded and conserved
  #   across a period boundary on their own, and gross is their rounded sum
  #   (overtime pay is the remainder). So a workweek's gross can be $0.01 off
  #   rounding its exact total once, and a spanning week's cents can move
  #   between the two periods' buckets by $0.01. The step-3 equality check
  #   (§4.3) must reprice with this same rounding, not a single rounding.
  module WorkweekRegularRate
    WEIGHTED_METHOD = "weighted_average_29_cfr_778_115"
    SINGLE_RATE_METHOD = "single_rate"
    CONTRACTOR_METHOD = "contractor_straight_time"

    EXACT_SECONDS_FORMAT = %r{\A-?\d+/[1-9]\d*\z}

    module_function

    # A day's exact worked seconds as the Rational the overtime allocator
    # takes. Accepts a Rational, an Integer, or the "numerator/denominator"
    # string NativeDayProjection writes as `exact_worked_seconds_rational`.
    # A Float or BigDecimal is refused: either can lose the exact value.
    def decode_exact_seconds(value)
      case value
      when Rational then value
      when Integer then value.to_r
      when String
        raise ArgumentError, "exact_seconds must be \"numerator/denominator\", got #{value.inspect}" unless value.match?(EXACT_SECONDS_FORMAT)

        Rational(value)
      else
        raise ArgumentError, "exact_seconds must be a Rational, Integer or \"numerator/denominator\" string, got #{value.class}"
      end
    end

    # The exact string form, the inverse of #decode_exact_seconds.
    def encode_exact_seconds(value)
      rational = decode_exact_seconds(value)
      "#{rational.numerator}/#{rational.denominator}"
    end

    # The workweek's regular and overtime split per day: the allocator the
    # preview calls (Timekeeping::PolicyEvaluator.allocate_workweek_overtime),
    # with each day's exact_seconds decoded exactly first.
    #
    # day_entries: [{ work_date:, exact_seconds:, reported_seconds:, exempt: }]
    def allocate(day_entries:, weekly_threshold_seconds:, daily_threshold_seconds: nil)
      Timekeeping::PolicyEvaluator.allocate_workweek_overtime(
        day_entries: day_entries.map do |entry|
          {
            work_date: entry.fetch(:work_date),
            exact_seconds: decode_exact_seconds(entry.fetch(:exact_seconds)),
            reported_seconds: entry.fetch(:reported_seconds),
            exempt: entry.fetch(:exempt)
          }
        end,
        weekly_threshold_seconds: weekly_threshold_seconds,
        daily_threshold_seconds: daily_threshold_seconds
      )
    end

    # Splits whole seconds across weights by largest remainder; ties go to the
    # earlier weight. With no positive weight, everything goes to the first.
    def split_seconds(total, weights)
      total = total.to_i
      weight_sum = weights.sum
      return weights.map.with_index { |_weight, index| index.zero? ? total : 0 } unless weight_sum.positive?

      exact = weights.map { |weight| Rational(total * weight, weight_sum) }
      parts = exact.map(&:floor)
      remainder = total - parts.sum
      exact.each_with_index.sort_by { |value, index| [ -(value - value.floor), index ] }.first(remainder)
        .each { |_value, index| parts[index] += 1 }
      parts
    end

    # One day's resolved entries, one per rate. Each rate keeps its weighted
    # share of the day's worked seconds, and the day's overtime is split in
    # proportion to those shares. Per-rate overtime is only counted, never
    # priced at its own rate (see #price_workweek).
    #
    # day_rates: [[rate, label, employee_wage_rate_id, weight], ...] in the
    # order the preview builds them.
    def apportion_day(work_date:, workweek_started_on:, in_period:, worked_seconds:, overtime_seconds:, day_rates:)
      worked_parts = split_seconds(worked_seconds, day_rates.map(&:last))
      overtime_parts = split_seconds(overtime_seconds, worked_parts)
      day_rates.each_with_index.map do |(rate, label, wage_rate_id, _weight), index|
        {
          work_date: work_date,
          workweek_started_on: workweek_started_on,
          in_period: in_period,
          rate: rate,
          label: label,
          employee_wage_rate_id: wage_rate_id,
          worked_seconds: worked_parts[index],
          regular_seconds: worked_parts[index] - overtime_parts[index],
          overtime_seconds: overtime_parts[index]
        }
      end
    end

    # A workweek is mixed-rate when its worked entries (or, with none worked,
    # all its entries) carry more than one rate. Per 29 CFR 778.104 this is
    # decided per workweek, never across workweeks.
    def mixed_workweek?(entries)
      worked = entries.select { |entry| entry[:worked_seconds].positive? }
      (worked.any? ? worked : entries).map { |entry| entry[:rate] }.uniq.size > 1
    end

    # Exact straight-time pay: each worked second at its own rate.
    def straight_time(entries)
      entries.sum(0r) { |entry| Rational(entry[:worked_seconds], 3600) * entry[:rate].to_r }
    end

    # The 29 CFR 778.115 weighted regular rate, exact: straight-time pay over
    # all hours worked in the workweek. Zero when nothing was worked.
    def weighted_regular_rate(entries)
      worked_seconds = entries.sum { |entry| entry[:worked_seconds] }
      return 0r unless worked_seconds.positive?

      straight_time(entries) / Rational(worked_seconds, 3600)
    end

    # The exact overtime premium owed on `overtime_seconds` at `regular_rate`:
    # half the regular rate per overtime hour (the straight time is already
    # paid in #straight_time).
    def overtime_premium(regular_rate, overtime_seconds)
      Rational(1, 2) * regular_rate.to_r * Rational(overtime_seconds, 3600)
    end

    # Prices one workweek the way the preview does, for the part of it inside
    # the pay period. `entries` is the whole workweek's context: days before
    # the period start (a workweek that began in the prior period), days in
    # the period (in_period: true), and trailing days after it. Cents are
    # conserved across a period boundary by cumulative rounding:
    # round(before + in) - round(before). Entries marked old_clock: true (paid
    # by the clock Payroll replaced) count toward the week's hours and its
    # regular rate but carry no cents: that payroll rounded its own pay.
    #
    # Returns the preview's `workweek_rate_calculations` row ("calculation")
    # and the BigDecimal amounts it adds to the period totals.
    def price_workweek(workweek_started_on:, entries:, period_start_date:, mixed:, contractor: false)
      ww_start = workweek_started_on
      before_entries = entries.select { |e| e[:work_date] < period_start_date }
      carried_entries = before_entries.reject { |e| e[:old_clock] }
      in_entries = entries.select { |e| e[:in_period] }

      ww_worked_sec = entries.sum { |e| e[:worked_seconds] }
      ww_ot_sec = entries.sum { |e| e[:overtime_seconds] }
      ww_straight_r = straight_time(entries)
      ww_effective_rate_r = weighted_regular_rate(entries)

      period_ww_worked_sec = in_entries.sum { |e| e[:worked_seconds] }
      period_ww_reg_sec = in_entries.sum { |e| e[:regular_seconds] }
      period_ww_ot_sec = in_entries.sum { |e| e[:overtime_seconds] }

      before_straight_r = straight_time(carried_entries)
      in_straight_r = straight_time(in_entries)
      period_ww_straight_d = conserved_cents(before_straight_r, in_straight_r)

      before_ot_sec = before_entries.sum { |e| e[:overtime_seconds] }
      carried_ot_sec = carried_entries.sum { |e| e[:overtime_seconds] }
      prior_period_ot_hours = nil
      prior_period_partial_rate = nil
      prior_period_ot_true_up = nil

      if mixed
        before_ot_prem_r = overtime_premium(ww_effective_rate_r, carried_ot_sec)
        in_ot_prem_r = overtime_premium(ww_effective_rate_r, period_ww_ot_sec)
        period_ww_ot_premium_d = conserved_cents(before_ot_prem_r, in_ot_prem_r)
        period_ww_gross_d = (period_ww_straight_d + period_ww_ot_premium_d).round(2)

        # Regular pay is each regular hour at its own rate, and overtime pay
        # the rest (each overtime hour at its own rate plus the premium), as
        # Payroll time prices the paycheck's rate buckets.
        before_reg_pay_r = carried_entries.sum(0r) { |e| Rational(e[:regular_seconds], 3600) * e[:rate].to_r }
        in_reg_pay_r = in_entries.sum(0r) { |e| Rational(e[:regular_seconds], 3600) * e[:rate].to_r }
        period_ww_reg_pay_d = conserved_cents(before_reg_pay_r, in_reg_pay_r)
        period_ww_ot_pay_d = (period_ww_gross_d - period_ww_reg_pay_d).round(2)

        if ww_start < period_start_date && before_ot_sec.positive?
          before_worked_sec = before_entries.sum { |e| e[:worked_seconds] }
          before_partial_rate_r = before_worked_sec.positive? ? (straight_time(before_entries) / Rational(before_worked_sec, 3600)) : nil
          if before_partial_rate_r && before_partial_rate_r != ww_effective_rate_r
            before_partial_ot_prem_d = cents(overtime_premium(before_partial_rate_r, before_ot_sec))
            before_final_ot_prem_d = cents(overtime_premium(ww_effective_rate_r, before_ot_sec))
            prior_period_ot_hours = seconds_to_hours(before_ot_sec)
            prior_period_partial_rate = before_partial_rate_r.to_d(12).round(4).to_f
            prior_period_ot_true_up = (before_final_ot_prem_d - before_partial_ot_prem_d).round(2).to_f
          end
        end
      else
        before_reg_sec = carried_entries.sum { |e| e[:regular_seconds] }
        before_reg_pay_r = Rational(before_reg_sec, 3600) * ww_effective_rate_r
        in_reg_pay_r = Rational(period_ww_reg_sec, 3600) * ww_effective_rate_r
        period_ww_reg_pay_d = conserved_cents(before_reg_pay_r, in_reg_pay_r)

        before_ot_pay_r = Rational(3, 2) * ww_effective_rate_r * Rational(carried_ot_sec, 3600)
        in_ot_pay_r = Rational(3, 2) * ww_effective_rate_r * Rational(period_ww_ot_sec, 3600)
        period_ww_ot_pay_d = conserved_cents(before_ot_pay_r, in_ot_pay_r)

        period_ww_gross_d = (period_ww_reg_pay_d + period_ww_ot_pay_d).round(2)
        period_ww_ot_premium_d = (period_ww_gross_d - period_ww_straight_d).round(2)
      end

      calculation_method = if !mixed
        SINGLE_RATE_METHOD
      elsif contractor
        CONTRACTOR_METHOD
      else
        WEIGHTED_METHOD
      end
      calc = {
        "workweek_started_on" => ww_start.iso8601,
        "workweek_ended_on" => (ww_start + 6.days).iso8601,
        "calculation_method" => calculation_method,
        "workweek_worked_seconds" => ww_worked_sec,
        "workweek_worked_hours" => seconds_to_hours(ww_worked_sec),
        "workweek_overtime_seconds" => ww_ot_sec,
        "workweek_overtime_hours" => seconds_to_hours(ww_ot_sec),
        "workweek_straight_time_pay" => cents(ww_straight_r).to_f,
        "effective_regular_rate" => ww_worked_sec.positive? ? ww_effective_rate_r.to_d(12).round(4).to_f : nil,
        "period_worked_seconds" => period_ww_worked_sec,
        "period_worked_hours" => seconds_to_hours(period_ww_worked_sec),
        "period_overtime_seconds" => period_ww_ot_sec,
        "period_overtime_hours" => seconds_to_hours(period_ww_ot_sec),
        "period_straight_time_pay" => period_ww_straight_d.to_f,
        "period_overtime_premium_pay" => period_ww_ot_premium_d.to_f,
        "period_regular_pay" => period_ww_reg_pay_d.to_f,
        "period_overtime_pay" => period_ww_ot_pay_d.to_f,
        "period_gross_pay" => period_ww_gross_d.to_f
      }
      if prior_period_ot_true_up
        calc["prior_period_overtime_hours"] = prior_period_ot_hours
        calc["prior_period_partial_regular_rate"] = prior_period_partial_rate
        calc["prior_period_ot_true_up"] = prior_period_ot_true_up
        calc["prior_period_ot_true_up_applied_to_gross"] = false
      end

      {
        calculation: calc,
        straight_time_pay: period_ww_straight_d,
        overtime_premium_pay: period_ww_ot_premium_d,
        regular_pay: period_ww_reg_pay_d,
        overtime_pay: period_ww_ot_pay_d,
        gross_pay: period_ww_gross_d
      }
    end

    # Every workweek priced (in workweek order) and the period totals:
    # the preview's [workweek_rate_calculations, totals].
    def price(resolved_by_ww:, period_start_date:, mixed_workweek_starts:, contractor: false)
      totals = Hash.new(0.to_d)
      calculations = resolved_by_ww.keys.sort.map do |ww_start|
        priced = price_workweek(
          workweek_started_on: ww_start,
          entries: resolved_by_ww[ww_start],
          period_start_date: period_start_date,
          mixed: mixed_workweek_starts.include?(ww_start),
          contractor: contractor
        )
        %i[straight_time_pay overtime_premium_pay regular_pay overtime_pay gross_pay].each { |key| totals[key] += priced[key] }
        priced[:calculation]
      end

      [
        calculations,
        {
          straight_time_pay: totals[:straight_time_pay].round(2),
          overtime_premium_pay: totals[:overtime_premium_pay].round(2),
          regular_pay: totals[:regular_pay].round(2),
          overtime_pay: totals[:overtime_pay].round(2),
          gross_pay: totals[:gross_pay].round(2)
        }
      ]
    end

    # One row per workweek per rate, for worked entries only: the preview's
    # `rate_segments`.
    def rate_segments(resolved_by_ww)
      segments = []
      resolved_by_ww.keys.sort.each do |ww_start|
        grouped = resolved_by_ww[ww_start].select { |entry| entry[:worked_seconds].positive? }
          .group_by { |entry| [ entry[:rate], entry[:label], entry[:employee_wage_rate_id], entry[:old_clock] == true ] }

        grouped.keys.sort_by { |rate, label, id, old_clock| [ rate, label.to_s, id.to_i, old_clock ? 1 : 0 ] }.each do |key|
          rate, label, wage_rate_id, old_clock = key
          entries = grouped.fetch(key)
          ww_seconds = entries.sum { |e| e[:worked_seconds] }
          period_seconds = entries.sum { |e| e[:in_period] ? e[:worked_seconds] : 0 }
          period_overtime_seconds = entries.sum { |e| e[:in_period] ? e[:overtime_seconds] : 0 }

          segments << {
            "workweek_started_on" => ww_start.iso8601,
            "rate" => rate.to_f,
            "label" => label,
            "employee_wage_rate_id" => wage_rate_id,
            "workweek_worked_seconds" => ww_seconds,
            "workweek_worked_hours" => seconds_to_hours(ww_seconds),
            "workweek_straight_time_pay" => cents(Rational(ww_seconds, 3600) * rate.to_r).to_f,
            "period_worked_seconds" => period_seconds,
            "period_worked_hours" => seconds_to_hours(period_seconds),
            "period_overtime_seconds" => period_overtime_seconds,
            "period_straight_time_pay" => cents(Rational(period_seconds, 3600) * rate.to_r).to_f,
            "dates" => entries.map { |e| e[:work_date].iso8601 }.sort
          }
          segments.last["old_clock"] = true if old_clock
        end
      end
      segments
    end

    def cents(rational)
      rational.to_d(12).round(2)
    end

    def conserved_cents(before_rational, in_rational)
      (cents(before_rational + in_rational) - cents(before_rational)).round(2)
    end

    def seconds_to_hours(seconds)
      (seconds.to_d / 3600).round(2).to_f
    end
  end
end
