# frozen_string_literal: true

module PayPeriodReadiness
  # Warns when a client's next regular pay period is not ready before its time
  # cutoff. Each time source decides what "ready" means through an adapter:
  #
  # - CalendarSource (AIRE today): the pay run exists and AIRE confirmed the
  #   published cutoff. Publisher refuses a first publication after the
  #   cutoff, and nothing creates or publishes the next period on its own.
  # - NativeTimekeeping: the pay period exists. Native cutoffs and notices
  #   resolve from existing pay periods.
  #
  # Clients with neither get no warning. Periods come from the confirmed pay
  # schedule, so a period shows before its pay run exists. Warn only: this
  # never creates a pay run or publishes a calendar.
  #
  # One pass loads every client's sources, schedules, runs and calendar
  # delivery state for a bounded range of period ends, then screens every
  # cycle in it without assuming cutoffs follow period order. Only cycles that
  # can warn are priced exactly, through AirePayrollCalendar::Contract, so the
  # query count grows with warnings shown, not with clients.
  class Check
    LEAD_TIME = 5.days
    STATES = %w[needs_pay_run needs_publication publication_pending publication_failed cutoff_missed].freeze
    STATE_ORDER = { "cutoff_missed" => 0, "publication_failed" => 1 }.freeze
    # A weekend or bank holiday moves a scheduled payday by a few days.
    PAYDAY_SHIFT_DAYS = 7
    MAX_PAYDAY_OFFSET_DAYS = CompanyPaySchedule::MAX_EXCEPTION_OFFSET_DAYS
    MAX_CUTOFF_DAYS = CompanyPaySchedule::MAX_TIME_TRACKING_CUTOFF_DAYS
    MAX_PERIOD_DAYS = 31
    # A cutoff falls at most the previous payday offset plus the cutoff days
    # after the period starts (after_previous_regular_payday), and at earliest
    # the cutoff days before payday (before_pay_date). A missed cutoff stays
    # open until payday. So only period ends in this range can warn.
    LOOKBACK_DAYS = MAX_PAYDAY_OFFSET_DAYS + PAYDAY_SHIFT_DAYS + MAX_CUTOFF_DAYS + 1
    LOOKAHEAD_DAYS = LEAD_TIME.in_days.to_i + PAYDAY_SHIFT_DAYS + MAX_CUTOFF_DAYS + 1
    PREDECESSOR_CODES = %w[previous_regular_payday_required previous_regular_payday_invalid].freeze

    Cycle = Struct.new(:company, :adapter, :schedule, :start_date, :end_date, :run, keyword_init: true)

    def self.for_companies(companies, now: Time.current)
      new(companies, now: now).alerts
    end

    def initialize(companies, now: Time.current)
      @companies = Array(companies)
      @now = now
      @today = PayrollBusinessClock.date_for(now)
      @ends = (@today - LOOKBACK_DAYS)..(@today + LOOKAHEAD_DAYS)
    end

    def alerts
      adapters = load_adapters
      return [] if adapters.empty?

      load_schedules_and_runs(adapters.keys)
      CalendarSource.preload(adapters.values.grep(CalendarSource), @runs_by_dates.values.flatten)
      cycles(adapters).filter_map { |cycle| alert_for(cycle) if candidate?(cycle) }
        .sort_by { |alert| [ STATE_ORDER.fetch(alert[:state], 2), alert[:cutoff_at], alert[:company_name].to_s.downcase ] }
    end

    private

    # An external calendar source wins; native timekeeping applies only when
    # the client has no external time source at all.
    def load_adapters
      ids = @companies.map(&:id)
      sources = TimeTrackingSource.active.where(company_id: ids).includes(:lock_rollout_selection).to_a.group_by(&:company_id)
      calendar = @companies.to_h { |company| [ company.id, sources.fetch(company.id, []).find { |source| source.supports?(:payroll_calendar_v2) } ] }.compact
      complete = TimeTrackingSource.historical_reconciliation_complete_ids(calendar.values).to_set
      sourceless = @companies.reject { |company| sources.key?(company.id) }
      native = ModuleSwitch.enabled_company_ids(sourceless, Timekeeping::PhoneClock::SWITCH_KEY).to_set

      @companies.each_with_object({}) do |company, adapters|
        source = calendar[company.id]
        adapter = if source
          CalendarSource.new(company, source, history_complete: complete.include?(source.id))
        elsif native.include?(company.id)
          NativeTimekeeping.new(company)
        end
        adapters[company.id] = adapter if adapter&.enabled?
      end
    end

    def load_schedules_and_runs(company_ids)
      @schedules = CompanyPaySchedule.where(company_id: company_ids)
        .where("effective_on <= ?", @ends.end).where("ends_on IS NULL OR ends_on >= ?", @ends.begin - MAX_PERIOD_DAYS)
        .order(effective_on: :desc, id: :desc).to_a.group_by(&:company_id)
      runs = PayPeriod.portal_submission_runs.where(company_id: company_ids, end_date: (@ends.begin - MAX_PERIOD_DAYS - 1)..@ends.end)
        .order(:id).to_a
      @runs_by_dates = runs.group_by { |run| [ run.company_id, run.start_date, run.end_date ] }
      @runs_by_end = runs.group_by { |run| [ run.company_id, run.end_date ] }
    end

    def cycles(adapters)
      @companies.flat_map do |company|
        adapter = adapters[company.id]
        next [] unless adapter

        catalog = PayrollSubmissions::Catalog.new(company: company, today: @today)
        @schedules.fetch(company.id, []).select(&:confirmed?).flat_map do |schedule|
          catalog.scheduled_cycles(schedule, from: @ends.begin, through: @ends.end).filter_map do |entry|
            next unless @ends.cover?(entry.end_date)
            next if adapter.first_period_start && entry.start_date < adapter.first_period_start

            Cycle.new(company: company, adapter: adapter, schedule: schedule, start_date: entry.start_date, end_date: entry.end_date,
              run: @runs_by_dates[[ company.id, entry.start_date, entry.end_date ]]&.first)
          end
        end.uniq { |cycle| [ cycle.start_date, cycle.end_date ] }
      end
    end

    # Screens a cycle from the loaded rows alone: ready and settled cycles
    # drop out, and so does any cycle whose earliest possible cutoff is past
    # the lead window or whose latest possible payday has passed.
    def candidate?(cycle)
      run = cycle.run
      return false if run&.committed? || cycle.adapter.ready?(run)

      latest_payday = run&.pay_date || nominal_pay_date(cycle.schedule, cycle.end_date)&.+(PAYDAY_SHIFT_DAYS)
      return false if latest_payday.nil? || latest_payday < @today
      # A sent cutoff can carry an admin lock time anywhere in its window.
      return true if cycle.adapter.sent?(run)

      earliest = earliest_cutoff_date(cycle)
      earliest.nil? || earliest <= PayrollBusinessClock.date_for(@now + LEAD_TIME)
    end

    def earliest_cutoff_date(cycle)
      schedule = cycle.schedule
      if schedule.time_tracking_cutoff_rule == "after_previous_regular_payday"
        previous_end = cycle.start_date - 1
        paydays = Array(@runs_by_end[[ cycle.company.id, previous_end ]]).map(&:pay_date)
        paydays << nominal_pay_date(schedule_for(cycle.company, previous_end), previous_end)&.-(PAYDAY_SHIFT_DAYS)
        earliest = paydays.compact.min
        earliest && earliest + schedule.time_tracking_cutoff_days
      else
        pay_date = cycle.run&.pay_date || nominal_pay_date(schedule, cycle.end_date)&.-(PAYDAY_SHIFT_DAYS)
        pay_date && pay_date - schedule.time_tracking_cutoff_days
      end
    end

    def alert_for(cycle)
      run = cycle.run
      period = run || provisional_period(cycle)
      return unless period.pay_date

      cutoff_at, estimated, schedule_blocker = cutoff_for(cycle, period)
      return unless cutoff_at

      adapter = cycle.adapter
      if cutoff_at <= @now
        return if period.pay_date < @today || (run && adapter.recovered?(run))

        state = "cutoff_missed"
      else
        return if cutoff_at - LEAD_TIME > @now

        state = run ? adapter.unready_state(run) : "needs_pay_run"
      end

      {
        key: "#{cycle.company.id}:#{cycle.start_date.iso8601}:#{cycle.end_date.iso8601}",
        company_id: cycle.company.id,
        company_name: cycle.company.name,
        source_kind: adapter.kind,
        source_name: adapter.source_name,
        state: state,
        start_date: cycle.start_date.iso8601,
        end_date: cycle.end_date.iso8601,
        pay_date: period.pay_date.iso8601,
        cutoff_at: cutoff_at.iso8601,
        warn_from: (cutoff_at - LEAD_TIME).iso8601,
        lead_days: LEAD_TIME.in_days.to_i,
        pay_period_id: run&.id,
        dates_provisional: run.nil? || estimated,
        schedule_blocker: schedule_blocker,
        publish_blocker: state == "needs_publication" ? adapter.publish_blocker(run) : nil,
        publication_error: run && %w[publication_failed cutoff_missed].include?(state) ? adapter.publication_error(run) : nil,
        connected_payroll_enabled: ConnectedPayrollMode.enabled?
      }
    end

    # The run's own contract cutoff when it has one (an admin lock time
    # counts), else the schedule's policy cutoff from Contract. When Contract
    # can't use the adjacent run (missing, or off its schedule), the cutoff is
    # an estimate from the scheduled previous payday, and an off-schedule
    # payday is reported as a blocker.
    def cutoff_for(cycle, period)
      if cycle.run && (contract_cutoff = cycle.adapter.contract_cutoff_at(cycle.run))
        return [ contract_cutoff, false, nil ]
      end

      [ AirePayrollCalendar::Contract.new(period, source: cycle.adapter.source).policy_cutoff_at, false, nil ]
    rescue AirePayrollCalendar::Contract::Error => e
      raise unless PREDECESSOR_CODES.include?(e.code)

      previous_end = cycle.start_date - 1
      scheduled = PaydayRule.proposed_pay_date(schedule_for(cycle.company, previous_end), previous_end)
      return [ nil, true, nil ] unless scheduled

      estimate = AirePayrollCalendar::Contract.new(period, source: cycle.adapter.source, previous_pay_date: scheduled).policy_cutoff_at
      [ estimate, true, e.code == "previous_regular_payday_invalid" ? e.message : nil ]
    end

    def provisional_period(cycle)
      PayPeriod.new(company: cycle.company, company_pay_schedule: cycle.schedule, start_date: cycle.start_date,
        end_date: cycle.end_date, pay_date: PaydayRule.proposed_pay_date(cycle.schedule, cycle.end_date),
        cycle: "regular", run_purpose: "regular", correction_status: nil, parallel_run: false)
    end

    def schedule_for(company, date)
      @schedules.fetch(company.id, []).find { |schedule| schedule.effective_on <= date && (schedule.ends_on.nil? || schedule.ends_on >= date) }
    end

    def nominal_pay_date(schedule, period_end)
      schedule&.scheduled_pay_date_for(period_end)
    end
  end
end
