# frozen_string_literal: true

module PaySchedule
  # A company's next regular payday, for the employee app and the client
  # dashboard. A real pay period wins: the next open regular run, when its
  # date is settled (§8a, see .real_period). With no upcoming run, the
  # company's confirmed pay schedule projects one, marked expected, through
  # the same PayrollSubmissions::Catalog#next_scheduled_entry payroll setup
  # uses. Nothing is created: the projection is only a date to show.
  #
  # No schedule, an unconfirmed one, or one with manual dates projects
  # nothing. A projection starts after the last regular run's period that
  # wasn't voided, so it never repeats a cycle Cornerstone already ran. Days
  # are Guam days (PayrollBusinessClock).
  class NextPayday
    Result = Struct.new(:pay_date, :expected, :pay_period, keyword_init: true)

    OPEN_STATUSES = %w[draft calculated approved committed].freeze
    # Back far enough that a cycle paid up to a month after it ends is still found.
    LOOKBACK = 62.days
    MAX_CYCLES = 24

    def self.for(company, today: PayrollBusinessClock.today)
      new(company, today: today).result
    end

    # The next real regular run whose date is settled: a committed run, or a
    # run created on a confirmed schedule that sets its own dates (a
    # manual-dates draft's date is tentative). A void+redo correction run
    # stands in for the run it replaced, as in PayPeriod.reportable_periods.
    # If the next run's date isn't settled, there is none rather than a later one.
    # A run already committed for today is paid: the next payday is after it,
    # as on the client dashboard, which drops finished runs.
    def self.real_period(company_id, today: PayrollBusinessClock.today)
      period = next_open_run(company_id, today)
      period if period && settled?(period)
    end

    def self.next_open_run(company_id, today)
      runs = regular_runs(company_id).where(status: OPEN_STATUSES, correction_status: [ nil, "correction" ])
      runs.where(pay_date: today.next_day..).or(runs.where(pay_date: today).where.not(status: "committed"))
        .order(pay_date: :asc, id: :asc).first
    end

    def self.regular_runs(company_id)
      PayPeriod.where(company_id: company_id, cycle: "regular", run_purpose: "regular", test_workspace_role: nil, parallel_run: false)
    end

    def self.settled?(period)
      return true if period.status == "committed"

      schedule = CompanyPaySchedule.find_by(id: period.company_pay_schedule_id, company_id: period.company_id)
      schedule&.confirmed? && !schedule.manual_dates?
    end

    def initialize(company, today:)
      @company = company
      @today = today
    end

    def result
      run = self.class.next_open_run(@company.id, @today)
      if run
        return unless self.class.settled?(run)

        return Result.new(pay_date: run.pay_date, expected: false, pay_period: run)
      end

      entry = expected_entry
      Result.new(pay_date: entry.pay_date, expected: true) if entry
    end

    private

    def expected_entry
      # Projected from the schedule in effect today, from its first day at the
      # earliest. Today's schedule must itself be confirmed with set dates, so a
      # confirmed schedule starting later can't stand in for an unconfirmed one.
      schedule = CompanyPaySchedule.for_date(@company.id, @today)
      return unless schedule&.confirmed? && !schedule.manual_dates?

      # A voided run that nothing replaced isn't a payroll that happened.
      last_end = self.class.regular_runs(@company.id).where("correction_status IS DISTINCT FROM ?", "voided").maximum(:end_date)
      cursor = [ @today - LOOKBACK, schedule.effective_on, last_end&.next_day ].compact.max
      catalog = PayrollSubmissions::Catalog.new(company: @company, today: @today)
      MAX_CYCLES.times do
        entry = catalog.next_scheduled_entry(on_or_after: cursor)
        return unless entry&.pay_date && entry.schedule.confirmed? && !entry.schedule.manual_dates?
        # A cycle that overlaps the last run's period is that run's, not a new one.
        return entry if entry.start_date >= cursor && entry.pay_date >= @today

        cursor = entry.end_date.next_day
      end
      nil
    end
  end
end
