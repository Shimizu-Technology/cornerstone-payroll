# frozen_string_literal: true

module EmployeeProfiles
  # The tax year whose W-2GU or 1099-NEC is coming next, and the date it is
  # due to the worker, for the employee app's Tax forms and Help. The date is
  # YearEnd::FilingProgress.due_date, the one the year-end checklist uses:
  # January 31, moved to the next weekday when that is a weekend (the IRS
  # Instructions for Forms W-2 and W-3 (2026) give February 1, 2027, since
  # January 31, 2027 is a Sunday; the 1099-NEC follows the same rule).
  # Until a year's date has passed, that year is the one coming.
  module TaxFormsDue
    def self.for(today = PayrollBusinessClock.today)
      year = today.year - 1
      year += 1 if today > YearEnd::FilingProgress.due_date(year)
      { tax_year: year, due_on: YearEnd::FilingProgress.due_date(year).iso8601 }
    end
  end
end
