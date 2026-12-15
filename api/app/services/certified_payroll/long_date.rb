# frozen_string_literal: true

module CertifiedPayroll
  # "June 8, 2026", the date format certified payroll messages use.
  module LongDate
    module_function

    def call(date)
      date.strftime("%B %-d, %Y")
    end
  end
end
