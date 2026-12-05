# frozen_string_literal: true

module W2c
  # Company W-3c totals: Previously Reported, Correct Information, and the
  # difference for Boxes 1-7, Box 11, and each Box 12 code across items.
  module W3cTotals
    module_function

    def call(items)
      items = Array(items)
      boxes = W2c::Fields::MONEY_FIELDS.index_with do |field|
        before = items.sum(BigDecimal("0")) { |item| BigDecimal(item.canonical_before[field]) }
        after = items.sum(BigDecimal("0")) { |item| BigDecimal(item.canonical_after[field]) }
        row(before, after)
      end

      codes = items.flat_map { |item| item.canonical_before["box12"].keys | item.canonical_after["box12"].keys }.uniq.sort
      box12 = codes.index_with do |code|
        before = items.sum(BigDecimal("0")) { |item| BigDecimal(item.canonical_before["box12"].fetch(code, "0")) }
        after = items.sum(BigDecimal("0")) { |item| BigDecimal(item.canonical_after["box12"].fetch(code, "0")) }
        row(before, after)
      end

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
