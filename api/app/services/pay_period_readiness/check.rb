# frozen_string_literal: true

module PayPeriodReadiness
  # Warns when a client's next regular pay period is not ready before its time
  # cutoff. Each time source decides what "ready" means through an adapter:
  #
  # - CalendarSource (AIRE today): the pay run exists and its cutoff is
  #   published to the source. Publisher refuses a first publication after the
  #   cutoff, and nothing creates or publishes the next period on its own.
  # - NativeTimekeeping: the pay period exists, so native timekeeping has a
  #   cutoff to enforce and notices to send.
  #
  # Clients with neither get no warning. Periods come from the confirmed pay
  # schedule, so a period shows before its pay run exists. Warn only: this
  # never creates a pay run or publishes a calendar.
  class Check
    LEAD_TIME = 5.days
    STATES = %w[needs_pay_run needs_publication cutoff_missed].freeze
    # How far back to look for a missed cutoff whose payday has not passed.
    # Covers the longest supported payday exception after period end.
    LOOKBACK_DAYS = CompanyPaySchedule::MAX_EXCEPTION_OFFSET_DAYS + 31
    MAX_PERIODS = 8

    # An external calendar source wins; native timekeeping applies only when
    # the client has no external time source at all.
    def self.adapter_for(company)
      sources = company.time_tracking_sources.active.to_a
      calendar_source = sources.find { |candidate| candidate.supports?(:payroll_calendar_v2) }
      return CalendarSource.new(company, calendar_source) if calendar_source
      return NativeTimekeeping.new(company) if sources.empty? && NativeTimekeeping.applies?(company)

      nil
    end

    # Two queries narrow a firm's clients to those with a time source or
    # native timekeeping before any per-client work.
    def self.candidates(companies)
      companies = companies.to_a
      with_source = TimeTrackingSource.active.where(company_id: companies.map(&:id)).distinct.pluck(:company_id)
      native = ModuleSwitch.enabled_company_ids(companies, Timekeeping::PhoneClock::SWITCH_KEY)
      ids = (with_source + native).to_set
      companies.select { |company| ids.include?(company.id) }
    end

    def self.for_companies(companies, now: Time.current)
      candidates(companies).flat_map { |company| new(company, now: now).alerts }
        .sort_by { |alert| [ alert[:state] == "cutoff_missed" ? 0 : 1, alert[:cutoff_at], alert[:company_name].to_s.downcase ] }
    end

    def initialize(company, now: Time.current, adapter: :detect)
      @company = company
      @now = now
      @today = PayrollBusinessClock.date_for(now)
      @adapter = adapter == :detect ? self.class.adapter_for(company) : adapter
    end

    def alerts
      return [] unless @adapter&.enabled?

      scheduled_periods.filter_map { |entry| alert_for(entry) }
    end

    private

    def catalog
      @catalog ||= PayrollSubmissions::Catalog.new(company: @company, today: @today)
    end

    # Confirmed schedule periods from the lookback through the first period
    # whose cutoff is still outside the lead window.
    def scheduled_periods
      cursor = [ @today - LOOKBACK_DAYS, @adapter.first_period_start ].compact.max
      entries = []
      MAX_PERIODS.times do
        entry = catalog.next_scheduled_entry(on_or_after: cursor)
        unless entry
          # No derivable schedule covers the cursor; skip to the next one.
          following = @company.company_pay_schedules.where("effective_on > ? AND effective_on <= ?", cursor, @today + LEAD_TIME + 31.days)
            .order(:effective_on, :id).first
          break unless following

          cursor = following.effective_on
          next
        end

        cursor = entry.end_date + 1
        next unless entry.schedule.confirmed?
        next if @adapter.first_period_start && entry.start_date < @adapter.first_period_start

        entries << entry
        cutoff = cutoff_at(entry, regular_run_for(entry))
        break if cutoff && cutoff - LEAD_TIME > @now
      end
      entries
    end

    def alert_for(entry)
      pay_period = regular_run_for(entry)
      return if @adapter.ready?(pay_period)

      cutoff_at = cutoff_at(entry, pay_period)
      return unless cutoff_at

      pay_date = pay_period&.pay_date || entry.pay_date
      if cutoff_at <= @now
        return unless missed_still_open?(pay_period, pay_date)

        state = "cutoff_missed"
      else
        return if cutoff_at - LEAD_TIME > @now

        state = pay_period ? "needs_publication" : "needs_pay_run"
      end

      {
        key: "#{@company.id}:#{entry.start_date.iso8601}:#{entry.end_date.iso8601}",
        company_id: @company.id,
        company_name: @company.name,
        source_kind: @adapter.kind,
        source_name: @adapter.source_name,
        state: state,
        start_date: entry.start_date.iso8601,
        end_date: entry.end_date.iso8601,
        pay_date: pay_date&.iso8601,
        cutoff_at: cutoff_at.iso8601,
        warn_from: (cutoff_at - LEAD_TIME).iso8601,
        lead_days: LEAD_TIME.in_days.to_i,
        pay_period_id: pay_period&.id,
        publish_blocker: state == "needs_publication" ? @adapter.publish_blocker(pay_period) : nil,
        connected_payroll_enabled: ConnectedPayrollMode.enabled?
      }
    end

    # The same run the calendar contracts treat as this period's regular payroll.
    def regular_run_for(entry)
      @regular_runs ||= {}
      key = [ entry.start_date, entry.end_date ]
      return @regular_runs[key] if @regular_runs.key?(key)

      @regular_runs[key] = regular_runs.where(start_date: entry.start_date, end_date: entry.end_date).order(:id).first
    end

    def regular_runs
      PayPeriod.where(company_id: @company.id).portal_submission_runs
    end

    # A missed cutoff stays listed until payday, unless the pay run is already
    # committed or the source says the recovery is done.
    def missed_still_open?(pay_period, pay_date)
      return false if pay_date.nil? || pay_date < @today
      return true unless pay_period

      !pay_period.committed? && !@adapter.recovered?(pay_period)
    end

    # The adapter's cutoff for an existing run (so an admin lock time counts),
    # else the schedule's policy cutoff.
    def cutoff_at(entry, pay_period)
      @cutoffs ||= {}
      key = [ entry.start_date, entry.end_date ]
      return @cutoffs[key] if @cutoffs.key?(key)

      @cutoffs[key] = (pay_period && @adapter.cutoff_at(pay_period)) || policy_cutoff_at(entry, pay_period)
    end

    # Mirrors AirePayrollCalendar::Contract#policy_cutoff_at and native
    # timekeeping's policy cutoff, which share the schedule's rule.
    def policy_cutoff_at(entry, pay_period)
      schedule = entry.schedule
      cutoff_date = if schedule.time_tracking_cutoff_rule == "after_previous_regular_payday"
        previous_pay_date = previous_regular_pay_date(entry)
        return unless previous_pay_date

        previous_pay_date + schedule.time_tracking_cutoff_days
      else
        pay_date = pay_period&.pay_date || entry.pay_date
        return unless pay_date

        pay_date - schedule.time_tracking_cutoff_days
      end
      hour, minute = schedule.payroll_cutoff_at_minutes.divmod(60)
      Time.find_zone!(schedule.timezone).local(cutoff_date.year, cutoff_date.month, cutoff_date.day, hour, minute)
    end

    # The adjacent regular run's payday, else the schedule's payday for it.
    def previous_regular_pay_date(entry)
      previous_end = entry.start_date - 1
      run = regular_runs.where(end_date: previous_end).order(:id).first
      return run.pay_date if run&.pay_date

      previous = catalog.next_scheduled_entry(on_or_after: previous_end)
      previous&.end_date == previous_end ? previous.pay_date : nil
    end
  end
end
