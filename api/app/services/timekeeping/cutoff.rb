# frozen_string_literal: true

module Timekeeping
  # Native timekeeping cutoff (p3.06, #879): which pay period's cutoff is
  # active, when it is, which notice stage workers and managers see, and who
  # has acknowledged it. Everything here is dark unless the company is an
  # active, operating demo or real company (not a practice copy) with
  # timekeeping.phone_clock on and a time cutoff mode other than off
  # (Timekeeping::CutoffMode). Nothing here writes to a pay period or touches
  # clocking.
  #
  # A notice is one pay period, notice version and cutoff time. Its stage is
  # 48h, 24h, 4h or locked (for NOTICE_RETENTION after the cutoff passes). An
  # acknowledgment matches one notice and stage, so a moved cutoff or the next
  # stage asks again. Payloads carry dates and counts only: no pay rates,
  # wages or worker names.
  module Cutoff
    SWITCH_KEY = "timekeeping.cutoff_controls"
    PARENT_KEY = Timekeeping::PhoneClock::SWITCH_KEY
    DEFAULT_TIME_ZONE = "Pacific/Guam"
    NOTICE_RETENTION = 3.days
    # How far back an open period still counts toward a worker's waiting
    # time. Older ones stay in shift review's pending queue, which has no date limit.
    OVERDUE_LOOKBACK = 1.year
    STAGE_WINDOWS = { "4h" => 4.hours, "24h" => 24.hours, "48h" => 48.hours }.freeze
    CANDIDATE_LIMIT = 6
    # Runs whose time can no longer change: paid, or archived payroll history.
    # Runs still open for time: listed, not excluded, so the status index can
    # seek them past a long history of committed and archived runs.
    OPEN_STATUSES = %w[draft calculated approved].freeze
    NOTICE_ID_FORMAT = /\A([1-9]\d{0,18})\.(\d{1,9})\.(\d{1,12})\z/

    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, message, status: :unprocessable_entity)
        @code = code
        @status = status
        super(message)
      end
    end

    Resolved = Data.define(:pay_period, :row, :policy_cutoff_at, :cutoff_at, :time_zone) do
      def source
        row&.override? ? "override" : "policy"
      end

      def notice_version
        row&.notice_version || 0
      end

      def notice_id
        [ pay_period.id, notice_version, cutoff_at.to_i ].join(".")
      end
    end

    module_function

    # Dark gate: a demo, or an active real company running live payroll, not
    # a practice copy, in an active organization, with the phone clock on and a
    # time cutoff mode other than off.
    def enabled?(company)
      company.is_a?(Company) && usable_company?(company) &&
        ModuleSwitch.on?(company, PARENT_KEY) && CutoffMode.on?(company)
    end

    # Phone clock and the timekeeping.cutoff_controls switch, whatever the
    # cutoff mode: the gate for period ownership, handoff rehearsals and
    # carried cutoff history, which are separate from notices and reminders.
    def controls_enabled?(company)
      company.is_a?(Company) && usable_company?(company) &&
        ModuleSwitch.on?(company, PARENT_KEY) && ModuleSwitch.on?(company, SWITCH_KEY)
    end

    def usable_company?(company, organization: company.organization)
      return false if company.practice_copy? || !organization&.active?

      company.demo? || (company.active? && company.operating?)
    end

    # enabled?, held for a write: the locks below, then the company's policy
    # settings row (FOR SHARE), so turning the mode off waits for this to finish.
    def with_enabled_company(company)
      with_open_switches(company, [ PARENT_KEY ]) do |locked_company|
        mode = TimekeepingPolicySetting.where(company_id: locked_company.id).lock("FOR SHARE").pick(:time_cutoff_mode)
        raise ModuleSwitch::Off, "The time cutoff is off" if mode.nil? || mode == CutoffMode::OFF

        yield locked_company
      end
    end

    # controls_enabled?, held for a write.
    def with_controls_enabled_company(company, company_lock: "FOR SHARE", &)
      with_open_switches(company, [ PARENT_KEY, SWITCH_KEY ], company_lock: company_lock, &)
    end

    # Locks Organization (FOR SHARE) -> Company (FOR SHARE by default;
    # company_lock: raises it, e.g. FOR NO KEY UPDATE) -> the open switches in
    # keys (FOR SHARE), the same order ModuleSwitch#transition uses, so a
    # switch-off waits for this to finish.
    # Company FOR SHARE (not FOR KEY SHARE) also makes a status or operating
    # change to the company wait, as the phone clock's own writes do.
    def with_open_switches(company, keys, company_lock: "FOR SHARE")
      TimekeepingCutoff.transaction do
        locked_org = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
        locked_company = Company.lock(company_lock).find(company.id)
        unless locked_company.organization_id == locked_org.id && usable_company?(locked_company, organization: locked_org)
          raise ModuleSwitch::Off, "This module is off"
        end

        locked_company.association(:organization).target = locked_org

        ModuleSwitch.with_open_family!(locked_company, parent_key: PARENT_KEY, required_keys: keys) do
          yield locked_company
        end
      end
    end

    def time_zone_for(pay_period)
      zone_name = schedule_for(pay_period)&.timezone.presence || DEFAULT_TIME_ZONE
      Time.find_zone(zone_name) || Time.find_zone!(DEFAULT_TIME_ZONE)
    end

    def schedule_for(pay_period)
      pay_period.company_pay_schedule || CompanyPaySchedule.for_date(pay_period.company_id, pay_period.start_date)
    end

    # The cutoff the pay schedule produces before any operator change, or nil
    # when the schedule can't produce one.
    def policy_cutoff_at(pay_period)
      schedule = schedule_for(pay_period)
      return unless schedule && pay_period.pay_date

      date = if schedule.time_tracking_cutoff_rule == "after_previous_regular_payday"
        previous = previous_regular_pay_date(pay_period)
        return unless previous

        previous + schedule.time_tracking_cutoff_days
      else
        pay_period.pay_date - schedule.time_tracking_cutoff_days
      end
      hour, minute = schedule.payroll_cutoff_at_minutes.divmod(60)
      time_zone_for(pay_period).local(date.year, date.month, date.day, hour, minute)
    end

    def previous_regular_pay_date(pay_period)
      candidates = PayPeriod.where(company_id: pay_period.company_id, end_date: pay_period.start_date - 1.day)
        .portal_submission_runs.where.not(id: pay_period.id).limit(2).pluck(:pay_date)
      candidates.length == 1 ? candidates.first : nil
    end

    # Approved window for an operator's lock time: from the start of the day
    # after the period ends to 11:59 PM two days before payday, local time.
    def window(pay_period)
      zone = time_zone_for(pay_period)
      first = pay_period.end_date + 1
      last = pay_period.pay_date - 2
      {
        earliest_at: zone.local(first.year, first.month, first.day),
        latest_at: zone.local(last.year, last.month, last.day, 23, 59)
      }
    end

    def resolve(pay_period, row: :load)
      row = TimekeepingCutoff.find_by(company_id: pay_period.company_id, pay_period_id: pay_period.id) if row == :load
      policy = policy_cutoff_at(pay_period)
      cutoff_at = row&.override? ? row.override_cutoff_at : policy
      return unless cutoff_at

      zone = time_zone_for(pay_period)
      Resolved.new(
        pay_period: pay_period,
        row: row,
        policy_cutoff_at: policy&.in_time_zone(zone),
        cutoff_at: cutoff_at.in_time_zone(zone),
        time_zone: zone.tzinfo.name
      )
    end

    # Regular, open runs (OPEN_STATUSES) whose cutoff hasn't been passed for longer
    # than the notice retention. The earliest one is the active cutoff.
    def candidate_periods(company, now:)
      floor = PayrollBusinessClock.date_for(now) - (NOTICE_RETENTION.in_days.ceil + 1)
      PayPeriod.where(company_id: company.id).portal_submission_runs
        .where(status: OPEN_STATUSES).where.not(pay_date: nil).where(pay_date: floor..)
        .includes(:company_pay_schedule).order(:end_date, :id).limit(CANDIDATE_LIMIT).to_a
    end

    # Every open regular period that ended within OVERDUE_LOOKBACK: the
    # current ones earliest first, then those past candidate_periods' payday
    # floor, newest first. For work still waiting, not for notices.
    def open_periods(company, now: Time.current)
      current = candidate_periods(company, now: now)
      today = PayrollBusinessClock.date_for(now)
      overdue = PayPeriod.where(company_id: company.id).portal_submission_runs
        .where(status: OPEN_STATUSES).where.not(pay_date: nil).where.not(id: current.map(&:id))
        .where(pay_date: ..today).where(end_date: (today - OVERDUE_LOOKBACK)..)
        .includes(:company_pay_schedule).order(end_date: :desc, id: :desc).to_a
      [ current, overdue ]
    end

    def active(company, now: Time.current)
      periods = candidate_periods(company, now: now)
      rows = TimekeepingCutoff.where(company_id: company.id, pay_period_id: periods.map(&:id)).index_by(&:pay_period_id)
      periods.lazy.filter_map { |period| resolve(period, row: rows[period.id]) }
        .find { |resolved| resolved.cutoff_at > now - NOTICE_RETENTION }
    end

    def stage(resolved, now)
      seconds = resolved.cutoff_at - now
      return (seconds > -NOTICE_RETENTION ? "locked" : "none") if seconds <= 0

      STAGE_WINDOWS.find { |_stage, window| seconds <= window }&.first || "none"
    end

    def state(resolved, now)
      resolved.cutoff_at <= now ? "locked" : "scheduled"
    end

    def format_time(time, zone_name)
      time&.in_time_zone(zone_name)&.iso8601
    end

    def period_json(pay_period, include_id: true)
      json = { start_date: pay_period.start_date.iso8601, end_date: pay_period.end_date.iso8601 }
      json[:id] = pay_period.id if include_id
      json
    end

    # The worker-safe notice: dates and stage only. nil when there's nothing
    # to show yet.
    def notice_json(resolved, now:, acknowledged:)
      notice_stage = stage(resolved, now)
      return if notice_stage == "none"

      {
        notice_id: resolved.notice_id,
        stage: notice_stage,
        cutoff_at: format_time(resolved.cutoff_at, resolved.time_zone),
        time_zone: resolved.time_zone,
        period: period_json(resolved.pay_period, include_id: false),
        acknowledged: acknowledged
      }
    end

    def acknowledgement_identity(resolved, stage)
      {
        company_id: resolved.pay_period.company_id,
        pay_period_id: resolved.pay_period.id,
        notice_version: resolved.notice_version,
        cutoff_at: resolved.cutoff_at,
        stage: stage
      }
    end

    def acknowledged?(resolved, stage, user: nil, employee: nil)
      return false if stage == "none"

      actor = user ? { user_id: user.id } : { employee_id: employee.id }
      TimekeepingCutoffAcknowledgement.exists?(acknowledgement_identity(resolved, stage).merge(actor))
    end

    # The notice for a worker (kiosk or phone), or nil when the feature is off
    # or there is nothing to show. Read only.
    def worker_notice(company:, employee:, now: Time.current)
      return unless own_worker?(company, employee) && enabled?(company)

      resolved = active(company, now: now)
      return unless resolved

      notice_stage = stage(resolved, now)
      notice_json(resolved, now: now, acknowledged: acknowledged?(resolved, notice_stage, employee: employee))
    end

    # How many of this worker's own finished shifts in one open pay period
    # still need a manager's approval: the first open period with any waiting,
    # else the active one with 0. Separate from the notice, which only shows
    # from 48 hours before the cutoff until NOTICE_RETENTION after it. nil when
    # the cutoff is off or no pay period is open. Read only; counts and dates,
    # never hours or pay.
    def worker_waiting_for_approval(company:, employee:, now: Time.current)
      return unless own_worker?(company, employee) && enabled?(company)

      current, overdue = open_periods(company, now: now)
      periods = current + overdue
      return if periods.empty?

      # One read of this worker's waiting shifts in the open periods' own
      # dates, then counted per period by effective work date.
      pending = CutoffPendingApprovals.pending_dates_for_employee(company, employee: employee, periods: periods, now: now)
      counts = periods.to_h do |period|
        [ period, pending.count { |first, last| last >= period.start_date && first <= period.end_date } ]
      end
      # Cutoff rows only for the periods that can be shown: the current ones and any with shifts waiting.
      usable = current + overdue.select { |period| counts[period].positive? }
      rows = TimekeepingCutoff.where(company_id: company.id, pay_period_id: usable.map(&:id)).index_by(&:pay_period_id)
      loaded = usable.to_set(&:id)
      # Any other period is read on its own, and only while looking for one to show.
      resolved_for = Hash.new { |cache, period| cache[period] = resolve(period, row: loaded.include?(period.id) ? rows[period.id] : :load) }
      resolved = usable.lazy.select { |period| counts[period].positive? }.filter_map { |period| resolved_for[period] }.first
      resolved ||= current.lazy.filter_map { |period| resolved_for[period] }.find { |candidate| candidate.cutoff_at > now - NOTICE_RETENTION }
      resolved ||= periods.lazy.filter_map { |period| resolved_for[period] }.first
      return unless resolved

      count = counts[resolved.pay_period]
      {
        count: count,
        cutoff_at: format_time(resolved.cutoff_at, resolved.time_zone),
        cutoff_passed: state(resolved, now) == "locked",
        time_zone: resolved.time_zone,
        period: period_json(resolved.pay_period, include_id: false)
      }
    end

    # A worker's notices come only from their own company.
    def own_worker?(company, employee)
      employee.present? && company.present? && employee.company_id == company.id
    end

    # Records an acknowledgment of the current notice and stage. Idempotent:
    # the same actor acknowledging again returns the first row. A notice that
    # has moved on is a 409, so the client refreshes; it never blocks clocking.
    # verify_actor, when given, runs inside the write transaction after the
    # company and switches are locked and before anything is written; it
    # re-checks the actor under lock and raises to refuse. The stage is judged
    # at the time the write can actually happen: when now is not given, the
    # clock is read after the lock waits and the actor recheck, so a 4h
    # acknowledgment that waited across the cutoff is a notice_changed, not a
    # stale 4h row. A given now (tests) is used as is.
    def acknowledge!(company:, notice_id:, stage:, surface:, user: nil, employee: nil, now: nil, verify_actor: nil)
      unless notice_id.is_a?(String) && notice_id.match?(NOTICE_ID_FORMAT) && TimekeepingCutoffAcknowledgement::STAGES.include?(stage)
        raise Error.new("invalid_notice", "Refresh the cutoff notice and try again.")
      end
      if (user.nil? == employee.nil?) || (employee && employee.company_id != company.id)
        raise Error.new("invalid_notice", "Refresh the cutoff notice and try again.")
      end

      with_enabled_company(company) do |locked_company|
        verify_actor&.call(locked_company)
        now ||= Time.current
        resolved = active(locked_company, now: now)
        unless resolved && resolved.notice_id == notice_id && stage(resolved, now) == stage
          raise Error.new("notice_changed", "The cutoff notice changed. Refresh it to see the latest.", status: :conflict)
        end

        identity = acknowledgement_identity(resolved, stage).merge(user ? { user_id: user.id } : { employee_id: employee.id })
        TimekeepingCutoffAcknowledgement.create_or_find_by!(identity) do |ack|
          ack.surface = surface
          ack.acknowledged_at = now
        end
        notice_json(resolved, now: now, acknowledged: true)
      end
    end
  end
end
