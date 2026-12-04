# frozen_string_literal: true

module RemittanceTaxDepositCalendar
  module_function

  def monthly_due_on(payday, day:, jurisdiction:)
    next_business_day(payday.next_month.change(day:), jurisdiction:)
  end

  def semiweekly_period_end(payday)
    close = payday.wday.in?(3..5) ? 5 : 2
    payday + (close - payday.wday) % 7
  end

  def semiweekly_due_on(payday, jurisdiction:, minimum_business_days:)
    period_end = semiweekly_period_end(payday)
    return BusinessCalendar.add_business_days(period_end, minimum_business_days, jurisdiction:) if minimum_business_days

    # Wed–Fri closes Friday and is due Wednesday. Sat–Tue closes Tuesday and is due Friday.
    next_business_day(period_end + (period_end.friday? ? 5 : 3), jurisdiction:)
  end

  def next_business_day(date, jurisdiction:)
    return date if BusinessCalendar.business_day?(date, jurisdiction:)

    BusinessCalendar.add_business_days(date, 1, jurisdiction:)
  end
end
