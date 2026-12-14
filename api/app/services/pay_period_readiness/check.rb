# frozen_string_literal: true

module PayPeriodReadiness
  # Warns when a client's next regular pay period is not ready before its time
  # cutoff. Each time source decides what "ready" means through an adapter:
  #
  # - CalendarSource (AIRE today): the pay run exists and the source confirmed
  #   the published cutoff. Publisher refuses a first publication after the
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
  # cycle in it without assuming cutoffs follow period order. The screen
  # bounds every payday in memory (a weekend or holiday moves it at most to
  # the next business day either side), so exact reads (Contract, PaydayRule)
  # run only for cycles that can warn.
  #
  # Delivery state is reported apart from cutoff timing: after a missed
  # cutoff, staff are told to lock without a published period only when the
  # period is known to be unpublished (nothing sent, or the source refused or
  # never received it); an unconfirmed delivery points to retrying it first.
  class Check
    LEAD_TIME = 5.days
    STATES = %w[needs_pay_run needs_schedule_fix needs_publication publication_pending publication_failed cutoff_missed].freeze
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
    # The source has, or may have, the cutoff: retry delivery before locking.
    UNCONFIRMED_DELIVERY = %w[pending unconfirmed].freeze

    # runs: every qualifying regular run for the period (same-date drafts are
    # allowed); run: the one a warning is about.
    Cycle = Struct.new(:company, :adapter, :schedule, :start_date, :end_date, :runs, :run, :expired_exception, keyword_init: true)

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
      load_history_onboardings(adapters.keys)
      CalendarSource.preload(adapters.values.grep(CalendarSource), @runs_by_dates.values.flatten)
      # Payday rule settings repeat per client and date across the cycles.
      CompanyFeatures.with_cache do
        cycles(adapters).filter_map { |cycle| alert_for(cycle) if candidate?(cycle) }
      end.sort_by { |alert| [ STATE_ORDER.fetch(alert[:state], 2), alert[:cutoff_at], alert[:company_name].to_s.downcase ] }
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
          CalendarSource.new(company, source, history_complete: complete.include?(source.id), now: @now)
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
      # Retired history is reference evidence, not the period's live run.
      runs = PayPeriod.portal_submission_runs.where(company_id: company_ids, end_date: (@ends.begin - MAX_PERIOD_DAYS - 1)..@ends.end)
        .where.not(status: "retired_history").order(:id).to_a
      @runs_by_dates = runs.group_by { |run| [ run.company_id, run.start_date, run.end_date ] }
      @runs_by_end = runs.group_by { |run| [ run.company_id, run.end_date ] }
    end

    # Converted prior-provider history that hasn't been turned on blocks new
    # runs (PayPeriod#starts_after_historical_ytd_boundary).
    def load_history_onboardings(company_ids)
      @history_onboardings = PriorProviderHistoryOnboarding.where(company_id: company_ids, status: "converted")
        .pluck(:company_id, :requires_admin_activation, :tax_year).group_by(&:first)
    end

    # The same pay-date-year rule PayPeriod validates when the run is created.
    def create_prerequisite(company, pay_date)
      blocking = @history_onboardings.fetch(company.id, []).any? do |_company_id, requires_admin_activation, tax_year|
        !requires_admin_activation || tax_year <= pay_date.year
      end
      return unless blocking

      { message: "Turn on year-to-date for the recorded previous-provider history before creating this pay run.",
        link_label: "Turn on YTD", path: "/companies/#{company.id}/prior-provider-history" }
    end

    def cycles(adapters)
      @companies.flat_map do |company|
        adapter = adapters[company.id]
        next [] unless adapter

        catalog = PayrollSubmissions::Catalog.new(company: company, today: @today)
        @schedules.fetch(company.id, []).select(&:confirmed?).flat_map do |schedule|
          schedule_ranges(catalog, schedule).filter_map do |start_date, end_date|
            next unless @ends.cover?(end_date)
            next if adapter.first_period_start && start_date < adapter.first_period_start

            runs = @runs_by_dates.fetch([ company.id, start_date, end_date ], [])
            Cycle.new(company: company, adapter: adapter, schedule: schedule, start_date: start_date, end_date: end_date,
              runs: runs, run: relevant_run(adapter, runs), expired_exception: schedule.payday_exception_expired_for?(end_date))
          end
        end.uniq { |cycle| [ cycle.start_date, cycle.end_date ] }
      end
    end

    # Catalog derives weekly periods only from an anchor date, but a weekly
    # schedule is valid with just its start weekday, which fixes every weekly
    # period. Readiness derives those here and leaves Catalog's other callers
    # unchanged.
    def schedule_ranges(catalog, schedule)
      if schedule.period_rule == "weekly" && schedule.period_anchor_date.nil? && schedule.period_start_weekday
        first = @ends.begin - 6
        start = first + ((schedule.period_start_weekday - first.wday) % 7)
        ranges = []
        while start <= @ends.end
          finish = start + 6
          ranges << [ start, finish ] if start >= schedule.effective_on && (schedule.ends_on.nil? || finish <= schedule.ends_on)
          start += 7
        end
        return ranges
      end

      catalog.scheduled_cycles(schedule, from: @ends.begin, through: @ends.end).map { |entry| [ entry.start_date, entry.end_date ] }
    end

    # The run to warn about when none is ready: one whose cutoff may already
    # have reached the source (so recovery is to retry delivery), then one the
    # source refused, then the newest. Manual-lock advice therefore appears
    # only when every run is unpublished or definitively refused.
    def relevant_run(adapter, runs)
      newest = ->(candidates) { candidates.max_by(&:id) }
      newest.(runs.select { |run| UNCONFIRMED_DELIVERY.include?(adapter.publication_status(run)) }) ||
        newest.(runs.select { |run| adapter.sent?(run) }) || newest.(runs)
    end

    # Screens a cycle from the loaded rows alone: ready and settled cycles
    # drop out, and so does any cycle whose earliest possible cutoff is past
    # the lead window or whose latest possible payday has passed.
    def candidate?(cycle)
      run = cycle.run
      # Ready when any of the period's regular runs is.
      return false if cycle.runs.any? { |candidate| candidate.committed? || cycle.adapter.ready?(candidate) }

      earliest_payday, latest_payday = run ? [ run.pay_date, run.pay_date ] : payday_bounds(cycle.schedule, cycle.end_date, cycle.expired_exception)
      return false if latest_payday.nil? || latest_payday < @today
      # A sent cutoff can carry an admin lock time anywhere in its window.
      return true if cycle.adapter.sent?(run)

      earliest = earliest_cutoff_date(cycle, earliest_payday)
      earliest.nil? || earliest <= (@now + LEAD_TIME).in_time_zone(cycle.schedule.timezone).to_date
    end

    def earliest_cutoff_date(cycle, earliest_payday)
      schedule = cycle.schedule
      if schedule.time_tracking_cutoff_rule == "after_previous_regular_payday"
        previous_end = cycle.start_date - 1
        previous_schedule = schedule_for(cycle.company, previous_end)
        bounds = payday_bounds(previous_schedule, previous_end, previous_schedule&.payday_exception_expired_for?(previous_end))
        recorded = Array(@runs_by_end[[ cycle.company.id, previous_end ]]).map(&:pay_date)
        # One adjacent run on a payday its schedule can produce is what the
        # contract uses; otherwise the cutoff may come from the schedule.
        exact = recorded.one? && bounds && recorded.first.between?(*bounds)
        earliest = (exact ? recorded : recorded + [ bounds&.first ]).compact.min
        earliest && earliest + schedule.time_tracking_cutoff_days
      else
        earliest_payday && earliest_payday - schedule.time_tracking_cutoff_days
      end
    end

    # The earliest and latest payday the schedule can give a period end,
    # without database reads. A weekend or bank holiday rule moves the
    # scheduled date only to the business day before or after it (or leaves
    # it for staff to decide), under either bank calendar. A payday exception
    # that has ended falls back to the standard maximum offset, since the
    # schedule needs fixing anyway.
    def payday_bounds(schedule, period_end, expired_exception)
      return unless schedule

      nominal = expired_exception ? period_end + CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS : schedule.scheduled_pay_date_for(period_end)
      return unless nominal

      options = BankingCalendar::CALENDARS.flat_map do |calendar|
        next [] if BankingCalendar.business_day?(nominal, calendar: calendar)

        [ BankingCalendar.previous_business_day(nominal, calendar: calendar), BankingCalendar.next_business_day(nominal, calendar: calendar) ]
      end
      [ (options + [ nominal ]).min, (options + [ nominal ]).max ]
    rescue BusinessCalendar::UnsupportedYearError
      [ nominal - PAYDAY_SHIFT_DAYS, nominal + PAYDAY_SHIFT_DAYS ]
    end

    def alert_for(cycle)
      run = cycle.run
      period = run || provisional_period(cycle)
      return unless period.pay_date

      cutoff_at, estimated, schedule_blocker = cutoff_for(cycle, period)
      return unless cutoff_at

      adapter = cycle.adapter
      needs_schedule_fix = run.nil? && cycle.expired_exception
      schedule_blocker ||= expired_exception_message(cycle.schedule) if needs_schedule_fix
      delivery = run ? adapter.publication_status(run) : "none"
      if cutoff_at <= @now
        return if period.pay_date < @today || cycle.runs.any? { |candidate| adapter.recovered?(candidate) }

        state = "cutoff_missed"
      else
        return if cutoff_at - LEAD_TIME > @now

        state = if run
          adapter.unready_state(run)
        else
          needs_schedule_fix ? "needs_schedule_fix" : "needs_pay_run"
        end
      end

      {
        key: "#{cycle.company.id}:#{cycle.start_date.iso8601}:#{cycle.end_date.iso8601}",
        company_id: cycle.company.id,
        company_name: cycle.company.name,
        source_kind: adapter.kind,
        source_name: adapter.source_name,
        state: state,
        publication_status: delivery,
        recovery: recovery(adapter, state, delivery),
        start_date: cycle.start_date.iso8601,
        end_date: cycle.end_date.iso8601,
        pay_date: period.pay_date.iso8601,
        cutoff_at: cutoff_at.iso8601,
        warn_from: (cutoff_at - LEAD_TIME).iso8601,
        lead_days: LEAD_TIME.in_days.to_i,
        pay_period_id: run&.id,
        dates_provisional: run.nil? || estimated,
        create_blocked: needs_schedule_fix,
        create_prerequisite: run.nil? ? create_prerequisite(cycle.company, period.pay_date) : nil,
        schedule_blocker: schedule_blocker,
        publish_blocker: state == "needs_publication" ? adapter.publish_blocker(run) : nil,
        publication_error: run ? adapter.publication_error(run) : nil,
        connected_payroll_enabled: ConnectedPayrollMode.enabled?
      }
    end

    # What a missed cutoff needs: retry an unconfirmed delivery first, or lock
    # in the source without a published period when it is known unpublished.
    def recovery(adapter, state, delivery)
      return unless state == "cutoff_missed" && adapter.kind == "calendar_source"

      UNCONFIRMED_DELIVERY.include?(delivery) ? "retry_delivery" : "lock_without_published_period"
    end

    # The run's own contract cutoff when it has one (an admin lock time
    # counts), else the source's policy cutoff from its contract. When the
    # contract can't use the adjacent run (missing, or off its schedule), the
    # cutoff is an estimate from the scheduled previous payday, and an
    # off-schedule payday is reported as a blocker.
    def cutoff_for(cycle, period)
      adapter = cycle.adapter
      if cycle.run && (contract_cutoff = adapter.contract_cutoff_at(cycle.run))
        return [ contract_cutoff, false, nil ]
      end

      [ adapter.policy_cutoff_at(period), cycle.expired_exception, nil ]
    rescue AirePayrollCalendar::Contract::Error => e
      raise unless PREDECESSOR_CODES.include?(e.code)

      previous_end = cycle.start_date - 1
      scheduled = PaydayRule.proposed_pay_date(schedule_for(cycle.company, previous_end), previous_end)
      return [ nil, true, nil ] unless scheduled

      off_schedule = e.code == "previous_regular_payday_invalid" || Array(@runs_by_end[[ cycle.company.id, previous_end ]]).one?
      [ adapter.policy_cutoff_at(period, previous_pay_date: scheduled), true, off_schedule ? e.message : nil ]
    end

    def provisional_period(cycle)
      pay_date = if cycle.expired_exception
        cycle.end_date + CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS
      else
        PaydayRule.proposed_pay_date(cycle.schedule, cycle.end_date)
      end
      PayPeriod.new(company: cycle.company, company_pay_schedule: cycle.schedule, start_date: cycle.start_date,
        end_date: cycle.end_date, pay_date: pay_date, cycle: "regular", run_purpose: "regular", correction_status: nil, parallel_run: false)
    end

    def expired_exception_message(schedule)
      "This pay schedule's payday exception ended on #{schedule.payday_exception_ends_on.strftime('%B %-d, %Y')}, " \
        "so it can't set this period's payday. Update the pay schedule, then create the pay run."
    end

    def schedule_for(company, date)
      @schedules.fetch(company.id, []).find { |schedule| schedule.effective_on <= date && (schedule.ends_on.nil? || schedule.ends_on >= date) }
    end
  end
end
