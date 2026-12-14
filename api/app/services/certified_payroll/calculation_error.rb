# frozen_string_literal: true

module CertifiedPayroll
  # A certified calculation that can't pay the paycheck correctly: hours that
  # disagree with the worksheet, an ambiguous or unpriced base rate, a date the
  # worker wasn't paid hourly, native clock time or imported hours on the same
  # paycheck, a marked paycheck calculated ordinarily, a correction that
  # replaces certified pay with the switch off (docs/certified-payroll/
  # CALCULATION_DESIGN.md §1.3-§1.5). The message names the worker and the fix.
  class CalculationError < StandardError; end

  module_function

  # "June 8, 2026", the date format certified messages use.
  def long_date(date)
    date.strftime("%B %-d, %Y")
  end
end
