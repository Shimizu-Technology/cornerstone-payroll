# frozen_string_literal: true

require "csv"

module PriorProviderHistory
  # The downloadable Cornerstone Register CSV: one row per paycheck, with the
  # pay period on every row. Every amount column is explicit; a blank cell is
  # imported as missing, never as zero. Breakdown cells list labeled lines as
  # "Regular: 1500.00; Overtime: 250.00" and may be left blank to use one line
  # for the whole amount. Register total columns are optional and, when
  # filled, must repeat the same values on every row of the pay period.
  module RegisterTemplate
    FILENAME = "cornerstone-register-template.csv"
    PERIOD_COLUMNS = %w[start_date end_date pay_date source_reference].freeze
    EMPLOYEE_COLUMNS = %w[employee_name ssn_last4 provider_payment_reference].freeze
    REGISTER_COLUMNS = Amounts::REGISTER_FIELDS.map { |field| "register_#{field}" }.freeze
    COLUMNS = (PERIOD_COLUMNS + EMPLOYEE_COLUMNS + Amounts::FIELDS + Amounts::BREAKDOWNS + REGISTER_COLUMNS).freeze
    REQUIRED_COLUMNS = %w[start_date end_date pay_date employee_name].freeze

    module_function

    def csv
      CSV.generate_line(COLUMNS.map { |column| safe_cell(column) })
    end

    # Spreadsheet apps run a cell that starts with one of these as a formula.
    def safe_cell(value)
      text = value.to_s
      text.start_with?("=", "+", "-", "@", "\t", "\r") ? "'#{text}" : text
    end
  end
end
