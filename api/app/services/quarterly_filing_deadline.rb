# frozen_string_literal: true

module QuarterlyFilingDeadline
  def self.nominal(year, quarter)
    Date.new(year, quarter * 3, -1).next_month.end_of_month
  end

  def self.weekday(date)
    date.saturday? ? date + 2 : date.sunday? ? date + 1 : date
  end
end
