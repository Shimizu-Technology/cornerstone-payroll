# frozen_string_literal: true

module W2c
  # Company W-3c totals: Previously Reported, Correct Information, and the
  # difference for Boxes 1-7, Box 11, and each Box 12 code across items.
  # Per the Form W-3c instructions, an item adds to a box's totals only when
  # that box changed on its W-2c, so a name-only or other-box correction
  # never adds its unchanged wages.
  module W3cTotals
    module_function

    def call(items)
      items = Array(items)
      pairs = items.map { |item| [ item.canonical_before, item.canonical_after ] }
      boxes = W2c::Fields::MONEY_FIELDS.index_with do |field|
        changed = pairs.reject { |before, after| BigDecimal(before[field]) == BigDecimal(after[field]) }
        row(changed.sum(BigDecimal("0")) { |before, _| BigDecimal(before[field]) },
          changed.sum(BigDecimal("0")) { |_, after| BigDecimal(after[field]) })
      end

      codes = pairs.flat_map { |before, after| before["box12"].keys | after["box12"].keys }.uniq.sort
      box12 = codes.index_with do |code|
        changed = pairs.map { |before, after| [ BigDecimal(before["box12"].fetch(code, "0")), BigDecimal(after["box12"].fetch(code, "0")) ] }
          .reject { |before, after| before == after }
        row(changed.sum(BigDecimal("0"), &:first), changed.sum(BigDecimal("0"), &:last))
      end.reject { |_code, totals| totals[:before] == "0.00" && totals[:after] == "0.00" }

      {
        employee_count: items.size,
        federal_fica_count: items.count(&:touches_federal_fica?),
        guam_withholding_count: items.count(&:touches_guam_withholding?),
        boxes: boxes,
        box12: box12
      }
    end

    def row(before, after)
      {
        before: W2c::Fields.money_string(before),
        after: W2c::Fields.money_string(after),
        difference: W2c::Fields.money_string(after - before)
      }
    end
  end
end
