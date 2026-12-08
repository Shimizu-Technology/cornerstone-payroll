# frozen_string_literal: true

module LoanSchedules
  # The next scheduled loan payday after a run, as the worksheet and loan
  # detail show it ("Not deducted this payday · Next: Dec 31, 2026"). Display
  # only: projected paydays use the rule's proposed date, so a payday that
  # still needs staff confirmation can move. Calculation never reads this.
  #
  # A loan that starts later (first deduction or balance date) gets the first
  # scheduled payday on or after its start. Each month is projected with the
  # schedule in effect for it, over the runs MonthPaydays counts (corrections
  # standing in for voided runs included). A month whose paydays a schedule
  # change could move has no single answer, so no estimate is shown.
  # calendars: a Hash shared across calls (one worksheet's loans), so each
  # company's schedules, runs and year calendars are loaded once.
  module NextPayday
    MONTHS_AHEAD = 3
    # How long before a month a payday-setting change can still move one of
    # its paydays: the longest pay-date offset an approved exception allows.
    LEAD_IN_DAYS = 31

    module_function

    def for(loan, after:, calendars: {})
      earliest = [ after.pay_date + 1, loan.first_deduction_date, loan.balance_as_of ].compact.max
      month = earliest.beginning_of_month
      (0..MONTHS_AHEAD).each do |offset|
        current = month + offset.months
        schedule = month_schedule(loan.company_id, current, calendars)
        return unless schedule

        in_month = pay_dates(schedule, current.year, calendars).select { |date| date.beginning_of_month == current }
        scheduled = in_month.size >= 2 ? in_month[1] : in_month.first
        return scheduled if scheduled && scheduled >= earliest
      end
      nil
    end

    # The schedule row that sets the month's paydays, or nil when none does
    # automatically or rows with different payday columns (§2) touch the
    # month or its lead-in (the date is uncertain then).
    def month_schedule(company_id, month, calendars)
      key = [ :schedule, company_id, month ]
      return calendars[key] if calendars.key?(key)

      rows = CompanyPaySchedule.where(company_id: company_id)
        .where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", month.end_of_month, month - LEAD_IN_DAYS)
        .order(:effective_on, :id).to_a
      settings = rows.map { |row| MonthPaydays::PAYDAY_COLUMNS.map { |column| row.public_send(column) } }.uniq
      calendars[key] = settings.one? && !rows.last.manual_dates? ? rows.last : nil
    end

    def pay_dates(schedule, year, calendars)
      calendars[[ schedule.company_id, schedule.id, year ]] ||= begin
        runs = calendars[[ :runs, schedule.company_id, year ]] ||=
          MonthPaydays.recorded_runs(schedule.company_id, Date.new(year - 1, 11, 1)..Date.new(year, 12, 31))
        # year_calendar orders rows by period, not pay date, and two runs can
        # share a pay date.
        PaydayRule.year_calendar(schedule, year, recorded: runs).fetch(:pay_dates)
          .map { |row| Date.iso8601(row.fetch(:pay_on).to_s) }.uniq.sort
      end
    end
  end
end
