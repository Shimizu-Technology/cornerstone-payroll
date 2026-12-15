# frozen_string_literal: true

module Timekeeping
  # Which rate buckets on a paycheck the payroll calculator prices from the
  # exact cents Payroll time recorded (NativePayApply#rate_plan: straight time
  # at each rate, overtime at the rate plus half the workweek's weighted
  # regular rate), instead of hours x rate.
  #
  # Only two paychecks qualify: one holding applied Payroll time, and a
  # correction copy (void and redo) whose buckets still match, cent for cent
  # and hour for hour, the Payroll time paycheck it descends from. A copy
  # whose hours, rates or cents changed is held, because hours x rate would
  # drop the weighted overtime. Any other paycheck ignores the keys, so a
  # manual entry can never price itself.
  module NativeExactPay
    KEYS = %w[regular_pay overtime_pay].freeze
    MAX_GENERATIONS = 20
    INCOMPLETE = "This paycheck's Payroll time pay is incomplete. Apply Payroll time again, then calculate."
    RATE_CHANGED = "A pay rate changed after Payroll time was applied, so its saved pay no longer matches. Apply Payroll " \
      "time again, then calculate."
    CHANGED = "Payroll time paid this worker's overtime at the weighted regular rate, and these hours, rates or amounts " \
      "changed in the correction, so they can't be repriced here. Enter the corrected hours again in the worksheet, " \
      "or keep the original hours."

    MISSING = "This paycheck's Payroll time pay rates are missing. Apply Payroll time again, or keep the original " \
      "hours, then calculate."
    UNRESOLVED = "This correction's original paycheck can't be traced back to a confirmed source, so its pay can't be " \
      "checked. Redo the payroll from the original run."

    module_function

    # One true/false per wage_rate_hours entry, or raises ArgumentError when
    # the saved cents can't be trusted. Trust comes from where the paycheck's
    # hours came from (trusted_source), never from a bucket's own keys. A
    # Payroll time paycheck, or a correction copy of one that had rate
    # buckets, must carry complete cents on every worked bucket, and a copy's
    # worked buckets must match its origin's one to one. Anything else is
    # held, not priced at hours x rate.
    def honored(item)
      entries = item.wage_rate_hours
      if entries.empty?
        raise ArgumentError, MISSING if requires_buckets?(item)

        return []
      end

      source = trusted_source(item)
      return entries.map { false } unless source

      if item.hours_source_key == NativePayApply::SOURCE_KEY
        # A holiday or PTO bucket with no worked pay saved before it carried
        # zero cents has nothing to keep; every other bucket must be complete.
        priced = entries.reject { |entry| unpriced_leave?(entry) }
        raise ArgumentError, INCOMPLETE unless priced.all? { |entry| complete?(entry) } && unique_rates?(entries)
        raise ArgumentError, RATE_CHANGED unless priced.all? { |entry| priced_at_saved_rate?(entry) }

        return entries.map { |entry| !unpriced_leave?(entry) }
      end

      relevant = relevant_entries(entries, source)
      unless relevant.all? { |entry| complete?(entry) && priced_at_saved_rate?(entry) } &&
          relevant.map { |entry| fingerprint(entry) }.sort == source.map { |entry| fingerprint(entry) }.sort
        raise ArgumentError, CHANGED
      end

      entries.map { |entry| relevant.any? { |row| row.equal?(entry) } }
    end

    # The worked buckets this paycheck's exact cents must come from, or nil
    # when its hours have a confirmed non-native source and ordinary pricing
    # applies:
    # - a Payroll time paycheck: its own saved buckets;
    # - a correction copy: the worked buckets of the Payroll time paycheck
    #   it descends from, which must all be complete;
    # - a correction whose lineage ends at a paycheck that is not Payroll
    #   time: nil.
    # A lineage that runs past MAX_GENERATIONS or loops, or a Payroll time
    # ancestor with incomplete buckets, is held. So is a copy with a broken
    # link that still carries exact cents.
    def trusted_source(item)
      if item.hours_source_key == NativePayApply::SOURCE_KEY
        worked = item.wage_rate_hours.select { |entry| worked?(entry) }
        return worked.presence && worked
      end
      return unless item.timekeeping_source == "correction_reference"

      kind, origin = lineage(item)
      case kind
      when :native
        worked = origin.wage_rate_hours.select { |entry| worked?(entry) }
        if worked.empty?
          # An ancestor that lost the buckets its application recorded can't
          # vouch for single-rate pay.
          raise ArgumentError, MISSING if applied_worked_buckets?(origin)

          return
        end
        raise ArgumentError, CHANGED unless worked.all? { |entry| complete?(entry) } && unique_rates?(worked)

        worked
      when :non_native
        nil
      when :broken
        raise ArgumentError, UNRESOLVED if item.wage_rate_hours.any? { |entry| carries_keys?(entry) }

        nil
      else
        raise ArgumentError, UNRESOLVED
      end
    end

    # Payroll time priced this paycheck's hours by rate bucket, so it can't be
    # paid without them: a Payroll time paycheck whose application recorded
    # worked buckets, or a correction copy of a Payroll time paycheck that had
    # worked buckets. Resolving the source raises for an untraceable lineage.
    # A single-rate Payroll time paycheck, an ordinary paycheck, or a
    # correction of one needs none.
    def requires_buckets?(item)
      return applied_worked_buckets?(item) if item.hours_source_key == NativePayApply::SOURCE_KEY
      return false unless item.timekeeping_source == "correction_reference"

      trusted_source(item).present?
    end

    # The Payroll time application that paid this paycheck recorded worked
    # rate buckets for it.
    def applied_worked_buckets?(item)
      application = NativeTimePayApplication.where(pay_period_id: item.pay_period_id).order(:id).last
      line = application&.lines&.find { |row| row["employee_id"] == item.employee_id && row["outcome"].in?(%w[applied unchanged]) }
      Array(line&.dig("wage_rate_hours")).any? { |entry| worked?(entry) }
    end

    # Where a correction copy's hours came from: [:native, paycheck],
    # [:non_native, paycheck], [:broken, nil] (a missing link) or
    # [:unresolved, nil] (too many generations, or a loop).
    def lineage(item)
      current = item
      seen = Set[item.id]
      MAX_GENERATIONS.times do
        return [ :non_native, current ] unless current.timekeeping_source == "correction_reference"

        current = current.financial_correction_origin_item
        return [ :broken, nil ] unless current
        return [ :unresolved, nil ] unless seen.add?(current.id)
        return [ :native, current ] if current.hours_source_key == NativePayApply::SOURCE_KEY
      end
      current.timekeeping_source == "correction_reference" ? [ :unresolved, nil ] : [ :non_native, current ]
    end

    # The entries that must match the trusted source: every worked bucket,
    # plus any bucket for a rate the source worked (so a zero-hour bucket that
    # still holds cents can't vanish).
    def relevant_entries(entries, source)
      rates = source.map { |entry| entry["employee_wage_rate_id"].to_s }.to_set
      entries.select { |entry| worked?(entry) || rates.include?(entry["employee_wage_rate_id"].to_s) }
    end

    # Hours or exact pay on the bucket.
    def worked?(entry)
      values = entry.values_at("regular_hours", "overtime_hours") + KEYS.filter_map { |key| entry[key] if entry.key?(key) }
      values.any? { |value| BigDecimal(value.to_s, exception: false)&.nonzero? }
    end

    # Holiday or PTO hours only: no worked hours and no worked pay.
    def leave_only?(entry)
      !worked?(entry) && entry.values_at("holiday_hours", "pto_hours").any? { |value| BigDecimal(value.to_s, exception: false)&.positive? }
    end

    # A leave-only bucket without exact-pay keys. Any key present, even an
    # unreadable one, makes it a bucket whose cents must be complete.
    def unpriced_leave?(entry)
      leave_only?(entry) && !carries_keys?(entry)
    end

    def unique_rates?(entries)
      ids = entries.map { |entry| entry["employee_wage_rate_id"].to_s }
      ids.uniq.size == ids.size
    end

    def carries_keys?(entry)
      KEYS.any? { |key| entry.key?(key) }
    end

    # Both amounts present, finite, whole cents and never negative.
    def complete?(entry)
      KEYS.all? do |key|
        next false unless entry.key?(key)

        value = BigDecimal(entry[key].to_s, exception: false)
        value&.finite? && !value.negative? && value.round(2) == value
      end
    end

    # The bucket's rate is still the rate its cents were computed at.
    def priced_at_saved_rate?(entry)
      saved = BigDecimal(entry["exact_rate"].to_s, exception: false)
      saved&.finite? && saved.round(2) == BigDecimal(entry["rate"].to_s).round(2)
    end

    def fingerprint(entry)
      [ entry["employee_wage_rate_id"].to_s,
        *entry.values_at("rate", "regular_hours", "overtime_hours", *KEYS).map { |value| value.to_d.round(2) } ]
    end
  end
end
