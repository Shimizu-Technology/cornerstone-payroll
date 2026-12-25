# frozen_string_literal: true

# One rule for neutralizing spreadsheet formulas in exported cells.
# A cell is treated as a formula when it starts with a control character, or
# with a formula sign after any run of whitespace (NBSP included), control or
# invisible format characters (zero-width space, BOM). The signs cover ASCII
# = + - @, their full-width forms and the Unicode minus sign. The cell is
# prefixed with an apostrophe so the spreadsheet shows it as text.
module CsvFormulaGuard
  PATTERN = /\A(?:\p{Cc}|[\p{Space}\p{Cc}\p{Cf}]*[=+\-@＝＋－＠−])/
  PLAIN_NUMBER = /\A-?\d+(?:\.\d+)?\z/

  module_function

  def formula?(text)
    text.match?(PATTERN)
  end

  # Plain numbers, negatives included, pass through unchanged.
  def neutralize(text)
    return text if text.match?(PLAIN_NUMBER)

    formula?(text) ? "'#{text}" : text
  end
end
