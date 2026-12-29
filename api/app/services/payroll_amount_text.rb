# frozen_string_literal: true

# Custom earning, custom deduction and add or subtract amounts that aren't a
# plain number. Saved as typed, "500abc" paid 500.00 and "1,000" paid 1.00;
# where the amount is read strictly, the line was dropped without a word.
# Each place a person types or imports one refuses it with these words,
# naming the person and the text, as PayrollHoursLimit.not_a_number_message
# does for hours. Blank stays 0, as before, and amounts already saved are
# read as they always were (PayrollEarningsRounding.line_amount).
module PayrollAmountText
  # The lists of lines on a paycheck and on an employee's usual pay.
  PAYCHECK_LISTS = %w[custom_earnings custom_deductions payroll_adjustments].freeze
  DEFAULT_LISTS = %w[default_custom_earnings default_payroll_adjustments].freeze

  module_function

  # The message to show for the first line whose amount isn't a number, or nil.
  # entries is a list of { label, amount } hashes or request parameters;
  # anything that isn't a list adds no lines, as before.
  def message(entries, person:)
    return nil unless entries.is_a?(Array)

    entries.each do |entry|
      data = plain(entry)
      next if PayrollHoursLimit.number?(data["amount"])

      return text_message(data["amount"], person: person, label: data["label"])
    end
    nil
  end

  # The first refusal among the named lists of params (a paycheck's or an
  # employee's), or nil. Lists the request leaves out aren't read.
  def first_message(params, lists, person:)
    data = plain(params)
    lists.each do |list|
      next unless data.key?(list)

      found = message(data[list], person: person)
      return found if found
    end
    nil
  end

  def text_message(value, person:, label: nil)
    name, line = person.to_s.strip.presence, label.to_s.strip.presence
    whose = name && line ? "#{name}'s #{line}" : name || line
    words = "\u201C#{value.to_s.strip.truncate(40)}\u201D isn't an amount of money. Type only the number, like 1000.00."
    whose.present? ? "#{whose}: #{words}" : words
  end

  def plain(value)
    return value.to_unsafe_h.stringify_keys if value.respond_to?(:to_unsafe_h)
    return value.to_h.stringify_keys if value.is_a?(Hash)

    {}
  end
end
