# frozen_string_literal: true

module EmployeeProfiles
  # The tax year whose W-2GU or 1099-NEC this worker gets next, and the date it
  # is due to them, for the employee app's Tax forms and Help. The date is
  # YearEnd::FilingProgress.due_date, the one the year-end checklist uses:
  # January 31, moved to the next weekday when that is a weekend (the IRS
  # Instructions for Forms W-2 and W-3 (2026) give February 1, 2027, since
  # January 31, 2027 is a Sunday; the 1099-NEC follows the same rule).
  # Until a year's date has passed, that year is the one coming.
  #
  # The app says "Your 2026 W-2GU is due to you by ...", so this is nil unless
  # finished payrolls here already mean a form for that year: any pay as an
  # employee, or a contractor's pay at the year's 1099-NEC threshold (or with
  # tax withheld), counted as Form1099NecAggregator counts payroll payments.
  # Someone who left before that year, or a contractor under the threshold, is
  # never promised a form that isn't coming.
  module TaxFormsDue
    module_function

    def for(employee, today = PayrollBusinessClock.today)
      year = coming_year(today)
      return unless owed?(employee, year)

      { tax_year: year, due_on: YearEnd::FilingProgress.due_date(year).iso8601 }
    end

    def coming_year(today)
      year = today.year - 1
      today > YearEnd::FilingProgress.due_date(year) ? year + 1 : year
    end

    def owed?(employee, year)
      paid = PayrollItem.financially_reportable.where(
        company_id: employee.company_id, employee_id: employee.id,
        pay_period_id: PayPeriod.reportable_committed
          .where(company_id: employee.company_id, pay_date: Date.new(year, 1, 1)..Date.new(year, 12, 31)).select(:id)
      )
      # .reportable, as YearEnd::W2PayrollItems reads wages.
      return paid.reportable.where.not(employment_type: "contractor").where("payroll_items.gross_pay > 0").exists? unless employee.contractor?

      gross, withheld = paid.where(employment_type: "contractor")
        .pick(Arel.sql("COALESCE(SUM(gross_pay), 0)"), Arel.sql("COALESCE(SUM(COALESCE(withholding_tax, 0)), 0)"))
      return true if withheld.positive?

      threshold = InformationReturnThreshold.find_by(form_type: "1099_nec", tax_year: year)&.threshold_amount
      threshold.present? && gross.positive? && gross >= threshold
    end
    private_class_method :coming_year, :owed?
  end
end
