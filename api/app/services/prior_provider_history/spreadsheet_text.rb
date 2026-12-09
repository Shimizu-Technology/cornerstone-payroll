# frozen_string_literal: true

module PriorProviderHistory
  # Text a spreadsheet app would run as a formula: a leading tab or carriage
  # return, or "=", "+", "-" or "@" after any leading whitespace. Shared by the
  # Register CSV template and the register importer so both escape the same way.
  module SpreadsheetText
    FORMULA_PREFIX = /\A(?:[\t\r]|\s*[=+\-@])/

    module_function

    def neutralize(value)
      value.is_a?(String) && value.match?(FORMULA_PREFIX) ? "'#{value}" : value
    end
  end
end
