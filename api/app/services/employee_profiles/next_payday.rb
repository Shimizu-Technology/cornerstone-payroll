# frozen_string_literal: true

module EmployeeProfiles
  # §8a: the employee app's next payday. Former employees never get one.
  # .period is the next real regular run with a settled date
  # (PaySchedule::NextPayday.real_period); My job reads rates on its end
  # date, as payroll does. .for adds the date the confirmed pay schedule
  # expects when no run exists yet, for the "Next payday" the app shows.
  class NextPayday
    def self.period(context, today: PayrollBusinessClock.today)
      return if context.former?

      PaySchedule::NextPayday.real_period(context.company_id, today: today)
    end

    def self.for(context, today: PayrollBusinessClock.today)
      return if context.former?

      PaySchedule::NextPayday.for(context.company, today: today)
    end
  end
end
