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

    module_function

    # One true/false per wage_rate_hours entry, or raises ArgumentError when
    # the saved cents can't be trusted. Trust comes from where the paycheck's
    # hours came from, never from a bucket's own keys: Payroll time writes
    # exact cents on every bucket it prices, so a Payroll time paycheck, or a
    # correction copy of one that had rate buckets, must carry them on every
    # bucket. A bucket that lost them (one key or both) is held, not priced at
    # hours x rate.
    def honored(item)
      entries = item.wage_rate_hours
      return [] if entries.empty?

      if item.hours_source_key == NativePayApply::SOURCE_KEY
        raise ArgumentError, INCOMPLETE unless entries.all? { |entry| complete?(entry) }
        raise ArgumentError, RATE_CHANGED unless entries.all? { |entry| priced_at_saved_rate?(entry) }

        return entries.map { true }
      end

      saved = origin_entries(item)
      return entries.map { false } unless saved

      entries.map do |entry|
        source = saved[entry["employee_wage_rate_id"].to_s]
        raise ArgumentError, CHANGED unless source && complete?(entry) && priced_at_saved_rate?(entry) &&
          fingerprint(entry) == fingerprint(source)

        true
      end
    end

    # The exact-pay buckets of the Payroll time paycheck a correction copy
    # descends from, by wage rate, or nil when it has none to keep.
    def origin_entries(item)
      origin = native_origin(item)
      return unless origin

      origin.wage_rate_hours.select { |entry| complete?(entry) }.index_by { |entry| entry["employee_wage_rate_id"].to_s }.presence
    end

    # The Payroll time paycheck a correction copy descends from, through
    # earlier correction generations, or nil.
    def native_origin(item)
      current = item
      MAX_GENERATIONS.times do
        return nil unless current.timekeeping_source == "correction_reference"

        current = current.financial_correction_origin_item
        return nil unless current
        return current if current.hours_source_key == NativePayApply::SOURCE_KEY
      end
      nil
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
