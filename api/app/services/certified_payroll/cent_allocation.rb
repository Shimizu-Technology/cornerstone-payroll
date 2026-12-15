# frozen_string_literal: true

module CertifiedPayroll
  # SPEC §5.2 step 7 (docs/certified-payroll/CALCULATION_DESIGN.md §6): round
  # one workweek's exact total once, half up, then hand the cents back to its
  # lines: each line gets its floored cents, and the k cents left go one each
  # to the largest remainders, ties by the line ordering key. A line with no
  # remainder never gets a cent, and 0 <= k <= the number of lines with one.
  module CentAllocation
    HUNDRED = BigDecimal("100")

    module_function

    # exact: [[ordering_key, BigDecimal dollars >= 0]] for one workweek.
    # Returns the allocated dollars (two decimals) in the same order.
    def allocate(exact)
      cents = exact.map { |_key, amount| amount * HUNDRED }
      floors = cents.map { |value| value.floor }
      remainders = cents.zip(floors).map { |value, floor| value - floor }
      total = cents.sum(BigDecimal("0")).round(0, BigDecimal::ROUND_HALF_UP).to_i
      k = total - floors.sum

      receivers = exact.each_index.select { |index| remainders[index].positive? }
        .sort_by { |index| [ -remainders[index], exact[index].first ] }
      if k.negative? || k > receivers.size
        raise ArgumentError, "Cent allocation out of range (k=#{k}, candidates=#{receivers.size})"
      end

      extra = receivers.first(k).to_set
      floors.each_with_index.map { |floor, index| BigDecimal(floor + (extra.include?(index) ? 1 : 0)) / HUNDRED }
    end
  end
end
