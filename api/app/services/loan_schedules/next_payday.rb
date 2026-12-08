# frozen_string_literal: true

module LoanSchedules
  # The next scheduled loan payday after a run, as the worksheet and loan
  # detail show it ("Not deducted this payday · Next: Dec 31, 2026"). Display
  # only: projected paydays use the rule's proposed date, so a payday that
  # still needs staff confirmation can move. Calculation never reads this.
  #
  # A loan that starts later (first deduction or balance date) gets the first
  # scheduled payday on or after its start. calendars: a Hash shared across
  # calls (one worksheet's loans), so each company's year calendar is built
  # once.
  module NextPayday
    MONTHS_AHEAD = 3

    module_function

    def for(loan, after:, calendars: {})
      schedule = CompanyPaySchedule.for_date(loan.company_id, after.pay_date)
      return unless schedule && !schedule.manual_dates?

      earliest = [ after.pay_date + 1, loan.first_deduction_date, loan.balance_as_of ].compact.max
      month = earliest.beginning_of_month
      years = (month.year..(month + MONTHS_AHEAD.months).year).to_a
      dates = years.flat_map { |year| pay_dates(schedule, year, calendars) }.uniq.sort
      (0..MONTHS_AHEAD).each do |offset|
        current = month + offset.months
        in_month = dates.select { |date| date.beginning_of_month == current }
        scheduled = in_month.size >= 2 ? in_month[1] : in_month.first
        return scheduled if scheduled && scheduled >= earliest
      end
      nil
    end

    def pay_dates(schedule, year, calendars)
      calendars[[ schedule.company_id, schedule.id, year ]] ||=
        PaydayRule.year_calendar(schedule, year).fetch(:pay_dates).map { |row| Date.iso8601(row.fetch(:pay_on).to_s) }
    end
  end
end
