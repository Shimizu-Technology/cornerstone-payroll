# frozen_string_literal: true

# Spreadsheet formula triggers (CWE-1236): a leading control character, or
# =, +, - or @ after any whitespace (no-break space included), control or
# invisible format characters. Such a cell is written with a leading apostrophe.
module CsvFormula
  PREFIX = /\A(?:[\x00-\x1f]|[\p{Space}\p{Cc}\p{Cf}]*[=+\-@])/

  def self.escape(value)
    value.is_a?(String) && value.match?(PREFIX) ? "'#{value}" : value
  end
end
