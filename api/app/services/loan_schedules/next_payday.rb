# frozen_string_literal: true

module LoanSchedules
  # The next scheduled loan payday after a run, as the worksheet and loan
  # detail show it ("Not deducted this payday · Next: Dec 31, 2026"). Display
  # only: projected paydays use the rule's proposed date, so a payday that
  # still needs staff confirmation can move. Calculation never reads this.
  module NextPayday
    MONTHS_AHEAD = 3

    module_function

    def for(loan, after:)
      schedule = CompanyPaySchedule.for_date(loan.company_id, after.pay_date)
      return unless schedule && !schedule.manual_dates?

      month = after.pay_date.beginning_of_month
      years = (month.year..(month + MONTHS_AHEAD.months).year).to_a
      dates = years.flat_map { |year| PaydayRule.year_calendar(schedule, year).fetch(:pay_dates) }
        .map { |row| Date.iso8601(row.fetch(:pay_on).to_s) }.uniq.sort
      (0..MONTHS_AHEAD).each do |offset|
        current = month + offset.months
        in_month = dates.select { |date| date.beginning_of_month == current }
        scheduled = in_month.size >= 2 ? in_month[1] : in_month.first
        return scheduled if scheduled && scheduled > after.pay_date
      end
      nil
    end
  end
end
