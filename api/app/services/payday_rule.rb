# frozen_string_literal: true

# What happens when a scheduled payday falls on a weekend or bank holiday.
#
# Pay dates decide the tax year wages belong to (Treas. Reg.
# § 31.3121(a)-2(a), § 31.3402(a)-1(b)), so the rule never moves a payday into
# another calendar year on its own: that always needs a person to confirm.
# Paying earlier is always legally safe. Paying later is limited by
# 22 GCA § 3201: wages are due within 7 days after the period ends
# (CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS, or a schedule's approved
# payday exception).
#
# Rules (operating profile setting payday.non_business_day_rule; firm default
# with a company override through PlatformConfigResolver):
#   keep_in_calendar_year  previous business day; if that is in the prior
#                          calendar year, the next business day if it is
#                          still within the legal limit; otherwise propose
#                          the previous business day and require confirmation
#   previous_business_day  previous business day
#   next_business_day      next business day within the legal limit;
#                          otherwise propose the previous business day and
#                          require confirmation
#   no_shift               keep the scheduled date (behavior before the rule)
#
# A backward shift also has a floor: the payday must stay after the period
# end, at least two days after it for AIRE, and after the time-tracking lock
# for a before-payday lock. A shift that breaks either limit needs a decision.
#
# The rule proposes dates for pay periods that don't exist yet and for
# payday edits. It never rewrites a stored pay date.
module PaydayRule
  RULES = %w[keep_in_calendar_year previous_business_day next_business_day no_shift].freeze
  DEFAULT_RULE = "keep_in_calendar_year"
  RULE_SETTING = "payday.non_business_day_rule"
  CALENDAR_SETTING = "payday.calendar"
  # year_calendar rows also use "recorded" for a pay period that exists.
  STATUSES = %w[on_schedule kept shifted needs_decision calendar_unavailable].freeze
  EXPECTED_PAYDAYS_PER_YEAR = { "weekly" => 52, "biweekly" => 26, "semimonthly" => 24, "monthly" => 12 }.freeze

  RULE_LABELS = {
    "keep_in_calendar_year" => "Previous business day, keeping the pay count in the calendar year",
    "previous_business_day" => "Previous business day",
    "next_business_day" => "Next business day (within 7 days of the period end)",
    "no_shift" => "Keep the scheduled date"
  }.freeze

  Decision = Data.define(
    :scheduled_on, :pay_on, :status, :rule, :calendar, :closure, :reason,
    :previous_on, :next_on, :limit_on, :floor_on, :period_end
  ) do
    def shifted? = status == "shifted"
    def needs_decision? = status == "needs_decision"
    def year_change? = pay_on.year != scheduled_on.year
    def moved? = pay_on != scheduled_on

    def as_json(*)
      {
        scheduled_on: scheduled_on.iso8601, pay_on: pay_on.iso8601, status: status,
        rule: rule, rule_label: RULE_LABELS.fetch(rule), calendar: calendar, closure: closure, reason: reason,
        year_change: year_change?, requires_confirmation: needs_decision? || year_change?,
        previous_on: previous_on&.iso8601, next_on: next_on&.iso8601,
        limit_on: limit_on&.iso8601, floor_on: floor_on&.iso8601, period_end: period_end.iso8601
      }
    end
  end

  class << self
    # The rule for a company whose profile hasn't stored one: its stored
    # baseline (no_shift for every company that predates the rule, until the
    # date staff reset it), else the firm default in effect, else the
    # researched default.
    def unset_rule_for(company, on:)
      return DEFAULT_RULE unless company
      baseline = company.payday_rule_baseline_on(on)
      return baseline if baseline

      firm = company.organization_id && OrganizationConfigDefault.for_date(company.organization_id, on)
      firm&.defines?(RULE_SETTING) ? firm.value_for(RULE_SETTING) : DEFAULT_RULE
    end

    # [rule, calendar] for a company on a date, through the layered settings.
    def settings_for(company, on:)
      features = CompanyFeatures.for(company, on: on)
      rule = features.option(RULE_SETTING)
      calendar = features.option(CALENDAR_SETTING)
      [ RULES.include?(rule) ? rule : "no_shift", BankingCalendar::CALENDARS.include?(calendar) ? calendar : BankingCalendar::DEFAULT_CALENDAR ]
    end

    # The decision for one period end on a schedule, or nil when the schedule
    # has no automatic payday.
    def decide_for(schedule, period_end, rule: nil, calendar: nil)
      return unless schedule && period_end

      scheduled_on = schedule.scheduled_pay_date_for(period_end)
      return unless scheduled_on

      if rule.nil? || calendar.nil?
        resolved_rule, resolved_calendar = settings_for(schedule.company, on: period_end)
        rule ||= resolved_rule
        calendar ||= resolved_calendar
      end
      Decider.new(schedule: schedule, period_end: period_end, scheduled_on: scheduled_on, rule: rule, calendar: calendar).call
    end

    # The pay date non-interactive callers show for a period that doesn't
    # exist yet: the rule's shifted date, or the scheduled date. A
    # needs_decision proposal is never used without staff confirming it.
    def proposed_pay_date(schedule, period_end)
      decision = decide_for(schedule, period_end)
      return schedule&.scheduled_pay_date_for(period_end) unless decision

      decision.shifted? ? decision.pay_on : decision.scheduled_on
    end

    # The payday an existing period was scheduled for, as recorded when it was
    # saved: its stored date when the rule moved it, otherwise the nominal
    # date. A later rule change never re-dates an existing period.
    def recorded_payday(schedule, pay_period)
      scheduled_on = schedule&.scheduled_pay_date_for(pay_period.end_date)
      return scheduled_on unless scheduled_on && recorded_rule_shift?(pay_period, scheduled_on)

      pay_period.pay_date
    end

    # Whether a regular period's pay date follows its schedule: the scheduled
    # date (always accepted, as before the rule), the rule's shifted date
    # today, or the shift recorded on the period when staff created it (so a
    # later setting change doesn't invalidate it).
    def pay_date_follows_schedule?(schedule, period_end, pay_date, pay_period: nil)
      return false unless schedule && period_end && pay_date

      scheduled_on = schedule.scheduled_pay_date_for(period_end)
      return false unless scheduled_on
      return true if pay_date == scheduled_on
      return true if pay_period && pay_period.pay_date == pay_date && recorded_rule_shift?(pay_period, scheduled_on)

      decision = decide_for(schedule, period_end)
      decision.shifted? && decision.pay_on == pay_date
    end

    # A shift recorded on the period that the rule could have made: a bank
    # calendar that closes the scheduled date and has the stored date as the
    # business day just before or after it. A staff-confirmed date elsewhere,
    # or a move away from an open scheduled date, stays off-schedule.
    def recorded_rule_shift?(pay_period, scheduled_on)
      return false unless pay_period.scheduled_pay_date == scheduled_on && pay_period.pay_date_shift_reason.present?

      BankingCalendar::CALENDARS.any? do |calendar|
        next false if BankingCalendar.business_day?(scheduled_on, calendar: calendar)

        [ BankingCalendar.previous_business_day(scheduled_on, calendar: calendar),
          BankingCalendar.next_business_day(scheduled_on, calendar: calendar) ].include?(pay_period.pay_date)
      end
    rescue BusinessCalendar::UnsupportedYearError
      false
    end

    # Period ends a schedule produces between two dates (inclusive), by its
    # period rule. Manual schedules produce none.
    def period_ends(schedule, from:, to:)
      case schedule.period_rule
      when "weekly"
        return [] if schedule.period_start_weekday.nil?

        end_wday = (schedule.period_start_weekday + 6) % 7
        first = from + ((end_wday - from.wday) % 7)
        first.step(to, 7).to_a
      when "biweekly"
        return [] if schedule.period_anchor_date.nil?

        anchor_end = schedule.period_anchor_date + 13
        offset = (from - anchor_end).to_i % 14
        first = offset.zero? ? from : from + (14 - offset)
        first.step(to, 14).to_a
      when "semimonthly"
        (from.beginning_of_month..to).select { |date| date.day == 15 || date == date.end_of_month }.select { |date| date >= from }
      when "semimonthly_nth_weekdays"
        PaySchedule::NthWeekdayCalendar.period_ends(schedule, from: from, to: to)
      else
        []
      end
    end

    # The year's paydays on a schedule after the rule, with the count per
    # calendar year and the 27th-check (or 25th) flag. Periods whose payday
    # lands in the year can end in the prior year, so the scan starts there.
    #
    # A regular pay period that already exists for a period end counts with
    # its stored pay date (status "recorded"), so a confirmed year change
    # shows in the counts; the rest are projected by the rule.
    #
    # Without a forced rule or calendar, each period uses the settings in
    # effect on its own period end (as decide_for does); the header shows the
    # settings in effect today, or at the year's edge.
    #
    # recorded: the saved runs to merge, instead of the default (one regular
    # run per end date). Scheduled loan deductions pass every eligible regular
    # run, duplicates included, and correction runs standing in for a voided
    # one (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §4.2). Runs outside this
    # calendar's window are ignored.
    def year_calendar(schedule, year, rule: nil, calendar: nil, recorded: nil)
      header_on = PayrollBusinessClock.today.clamp(Date.new(year, 1, 1), Date.new(year, 12, 31))
      header_rule, header_calendar = settings_for(schedule.company, on: header_on) if rule.nil? || calendar.nil?
      window = Date.new(year - 1, 11, 1)..Date.new(year, 12, 31)
      ends = period_ends(schedule, from: window.begin, to: window.end)
      recorded = recorded ? recorded.select { |run| window.cover?(run.end_date) } : recorded_periods(schedule.company_id, window)
      by_end = recorded.group_by(&:end_date).transform_values(&:first)
      tracking = tracking_for(schedule.company)
      rows = ends.filter_map do |period_end|
        period = by_end[period_end]
        # A saved run off this grid (say, after a schedule change) whose dates
        # include this period end replaces the projected period.
        next if period.nil? && recorded.any? { |run| run.start_date <= period_end && run.end_date >= period_end }

        period_rule, period_calendar = settings_for(schedule.company, on: period_end) if rule.nil? || calendar.nil?
        decision = decide(schedule, period_end, rule || period_rule, calendar || period_calendar, tracking)
        next unless decision
        next decision.as_json unless period

        recorded_row(decision.as_json, period)
      end
      matched = rows.filter_map { |row| row[:pay_period_id] }
      rows += (recorded - recorded.select { |run| matched.include?(run.id) }).map do |run|
        recorded_row({ period_end: run.end_date.iso8601, rule: rule || header_rule, rule_label: RULE_LABELS.fetch(rule || header_rule),
          calendar: calendar || header_calendar, closure: nil, previous_on: nil, next_on: nil, limit_on: nil, floor_on: nil }, run)
      end
      in_year = ->(row, key) { row.fetch(key).start_with?(year.to_s) }
      listed = rows.select { |row| in_year.(row, :pay_on) || in_year.(row, :scheduled_on) }
      count = rows.count { |row| in_year.(row, :pay_on) }
      scheduled_count = rows.count { |row| in_year.(row, :scheduled_on) }
      rule ||= header_rule
      calendar ||= header_calendar
      # A schedule that produces no periods (no biweekly anchor) has no count to flag.
      flags = ends.empty? ? [] : count_flags(schedule.frequency, year, count)
      {
        year: year, frequency: schedule.frequency, rule: rule, rule_label: RULE_LABELS.fetch(rule), calendar: calendar,
        pay_dates: listed.sort_by { |row| row.fetch(:scheduled_on) },
        count: count, scheduled_count: scheduled_count,
        expected_count: EXPECTED_PAYDAYS_PER_YEAR[schedule.frequency],
        flags: flags
      }
    end

    def count_flags(frequency, year, count)
      expected = EXPECTED_PAYDAYS_PER_YEAR[frequency]
      return [] if expected.nil? || count == expected

      if count > expected
        flag = {
          code: "extra_payday", year: year, count: count, expected: expected,
          message: "#{year} has #{count} #{frequency} pay dates instead of #{expected}."
        }
        if frequency.in?(%w[weekly biweekly])
          flag[:salary_choice] = "Salaried pay is not changed automatically: each check still pays annual salary ÷ #{expected}, " \
            "so salaried employees receive #{count}/#{expected} of their annual salary in #{year}. Decide with the client whether to keep " \
            "the per-check amount or divide by #{count} for #{year}."
        end
        [ flag ]
      else
        [ { code: "short_payday_year", year: year, count: count, expected: expected,
            message: "#{year} has #{count} #{frequency} pay dates instead of #{expected}." } ]
      end
    end

    # The first day of the period that ends on period_end, by the schedule's
    # period rule.
    def period_start_for(schedule, period_end)
      period_start(schedule, period_end)
    end

    private

    # Regular runs already created with period ends in the window, whatever
    # schedule they were on: one per end date, the live run or its
    # void-and-redo replacement (the latest wins).
    def recorded_periods(company_id, window)
      return [] if company_id.nil?

      PayPeriod.where(company_id: company_id, end_date: window, cycle: "regular", run_purpose: "regular",
        correction_status: [ nil, "correction" ], parallel_run: false, test_workspace_role: nil)
        .where.not(status: "retired_history").order(id: :desc).to_a.uniq(&:end_date)
    end

    # A saved run's row: its stored pay date, and the scheduled date stored
    # when it was saved (the schedule's lag may have changed since).
    def recorded_row(projected, period)
      scheduled_on = period.scheduled_pay_date || Date.iso8601(projected.fetch(:scheduled_on, period.pay_date.iso8601))
      projected.merge(scheduled_on: scheduled_on.iso8601, pay_on: period.pay_date.iso8601, status: "recorded",
        pay_period_id: period.id, reason: period.pay_date_shift_reason, year_change: period.pay_date.year != scheduled_on.year,
        requires_confirmation: false)
    end

    def period_start(schedule, period_end)
      case schedule.period_rule
      when "weekly" then period_end - 6
      when "biweekly" then period_end - 13
      when "semimonthly_nth_weekdays" then PaySchedule::NthWeekdayCalendar.period_start_for(schedule, period_end)
      else period_end.day == 15 ? period_end.change(day: 1) : period_end.change(day: 16)
      end
    end

    def tracking_for(company)
      sources = company.time_tracking_sources.active
      { aire: sources.exists?(source_type: "aire_services"), any: sources.exists? }
    end

    def decide(schedule, period_end, rule, calendar, tracking = nil)
      scheduled_on = schedule.scheduled_pay_date_for(period_end)
      return unless scheduled_on

      Decider.new(schedule: schedule, period_end: period_end, scheduled_on: scheduled_on, rule: rule, calendar: calendar,
        tracking: tracking).call
    end
  end

  class Decider
    # tracking: { aire:, any: } active time-tracking sources, when the caller
    # already looked them up for many decisions.
    def initialize(schedule:, period_end:, scheduled_on:, rule:, calendar:, tracking: nil)
      @tracking = tracking
      @schedule = schedule
      @period_end = period_end
      @scheduled_on = scheduled_on
      @rule = rule
      @calendar = calendar
    end

    def call
      closure = BankingCalendar.closure_reason(@scheduled_on, calendar: @calendar)
      return decision(@scheduled_on, "on_schedule", nil, nil) if closure.nil?
      if @rule == "no_shift"
        return decision(@scheduled_on, "kept", closure,
          "#{fmt(@scheduled_on)} is #{article(closure)}. This company keeps scheduled paydays, so it was not moved.")
      end

      @previous_on = BankingCalendar.previous_business_day(@scheduled_on, calendar: @calendar)
      @next_on = BankingCalendar.next_business_day(@scheduled_on, calendar: @calendar)
      @closure = closure
      case @rule
      when "previous_business_day" then previous_rule
      when "next_business_day" then next_rule
      else keep_in_calendar_year_rule
      end
    rescue BusinessCalendar::UnsupportedYearError => error
      decision(@scheduled_on, "calendar_unavailable", nil, error.message)
    end

    private

    def previous_rule
      return shifted(@previous_on, "Moved to the previous business day, #{fmt(@previous_on)}.") if previous_ok? && same_year?(@previous_on)

      needs_decision
    end

    def next_rule
      return shifted(@next_on, "Moved to the next business day, #{fmt(@next_on)}, #{lag(@next_on)}.") if next_ok? && same_year?(@next_on)

      needs_decision
    end

    # A backward shift that breaks the floor needs a decision, as a late
    # forward shift does; only a year change tries the next business day.
    def keep_in_calendar_year_rule
      if same_year?(@previous_on)
        return shifted(@previous_on, "Moved to the previous business day, #{fmt(@previous_on)}.") if previous_ok?

        return needs_decision
      end

      if next_ok? && same_year?(@next_on)
        return shifted(@next_on, "The previous business day, #{fmt(@previous_on)}, is in #{@previous_on.year}, so it moved to " \
          "the next business day, #{fmt(@next_on)}, #{lag(@next_on)}, keeping these wages in #{@scheduled_on.year}.")
      end

      needs_decision
    end

    # The proposal when no shift satisfies the rule: the previous business day
    # when it clears the floor (paid early, never late), else the next one
    # within the limit, else the scheduled date.
    def needs_decision
      proposed = if previous_ok? then @previous_on
      elsif next_ok? then @next_on
      else @scheduled_on
      end
      parts = [ previous_note, next_note ]
      parts << "Proposed: #{fmt(proposed)}." unless proposed == @scheduled_on
      parts << "Neither business day fits, so the scheduled date is kept; choose the pay date by hand." if proposed == @scheduled_on
      if proposed.year != @scheduled_on.year
        parts << "Confirm the year change to use it."
      else
        parts << "Confirm this pay date to use it."
      end
      decision(proposed, "needs_decision", @closure, "#{fmt(@scheduled_on)} is #{article(@closure)}. #{parts.join(' ')}")
    end

    def previous_note
      return "The previous business day, #{fmt(@previous_on)}, #{previous_problem_clause}." unless previous_ok?
      return "The previous business day, #{fmt(@previous_on)}, moves these wages into #{@previous_on.year}." unless same_year?(@previous_on)

      "The previous business day is #{fmt(@previous_on)}."
    end

    def next_note
      unless next_ok?
        return "The next business day, #{fmt(@next_on)}, is #{days_after(@next_on)} after the period ended on #{fmt(@period_end)}, " \
          "past the #{approved_exception? ? "approved #{max_offset}-day payday exception" : "#{max_offset}-day limit (22 GCA § 3201)"}."
      end
      return "The next business day, #{fmt(@next_on)}, moves these wages into #{@next_on.year}." unless same_year?(@next_on)

      "The next business day is #{fmt(@next_on)}, #{lag(@next_on)}."
    end

    def previous_problem_clause
      return "is on or before the period end (#{fmt(@period_end)})" if @previous_on <= @period_end
      if previous_payday_lock_floor && @previous_on < previous_payday_lock_floor
        return "is on or before the time-tracking lock (#{fmt(previous_payday_lock_floor - 1)}), set from the previous payday"
      end

      "leaves only #{days_after(@previous_on)} after the period ends; this schedule needs at least #{floor_days} " \
        "#{floor_days == 1 ? 'day' : 'days'} to lock time and finalize hours"
    end

    def previous_ok?
      @previous_on >= floor_on
    end

    def next_ok?
      @next_on <= limit_on
    end

    def same_year?(date)
      date.year == @scheduled_on.year
    end

    def shifted(date, detail)
      decision(date, "shifted", @closure, "#{fmt(@scheduled_on)} is #{article(@closure)}. #{detail}")
    end

    def decision(pay_on, status, closure, reason)
      PaydayRule::Decision.new(
        scheduled_on: @scheduled_on, pay_on: pay_on, status: status, rule: @rule, calendar: @calendar,
        closure: closure, reason: reason, previous_on: @previous_on, next_on: @next_on,
        limit_on: status.in?(%w[on_schedule kept calendar_unavailable]) ? nil : limit_on,
        floor_on: status.in?(%w[on_schedule kept calendar_unavailable]) ? nil : floor_on,
        period_end: @period_end
      )
    end

    def limit_on
      @period_end + max_offset
    end

    def max_offset
      return CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS unless approved_exception?

      @schedule.pay_date_offset_days.to_i
    end

    def approved_exception?
      @schedule.payday_exception? && @schedule.payday_exception_reason.present? &&
        !@schedule.payday_exception_expired_for?(@period_end)
    end

    def floor_on
      [ @period_end + floor_days, previous_payday_lock_floor ].compact.max
    end

    # With a lock set from the previous regular payday, the lock day must
    # stay before this payday (TimeTracking::PayrollCalendarContract).
    def previous_payday_lock_floor
      return @previous_payday_lock_floor if defined?(@previous_payday_lock_floor)

      @previous_payday_lock_floor = begin
        tracking = @tracking || PaydayRule.send(:tracking_for, @schedule.company)
        if tracking.fetch(:any) && @schedule.time_tracking_cutoff_rule == "after_previous_regular_payday" &&
            @schedule.period_rule.in?(%w[weekly biweekly semimonthly semimonthly_nth_weekdays])
          start = PaydayRule.send(:period_start, @schedule, @period_end)
          if start
            previous = PayPeriod.where(company_id: @schedule.company_id, end_date: start - 1, cycle: "regular", run_purpose: "regular",
              correction_status: [ nil, "correction" ], parallel_run: false, test_workspace_role: nil)
              .where.not(status: "retired_history").order(id: :desc).pick(:pay_date)
            previous && previous + @schedule.time_tracking_cutoff_days.to_i + 1
          end
        end
      end
    end

    # Never more lag than the schedule itself uses.
    def floor_days
      @floor_days ||= begin
        days = 1
        tracking = @tracking || PaydayRule.send(:tracking_for, @schedule.company)
        days = [ days, CompanyPaySchedule::MIN_AIRE_PAY_DATE_OFFSET_DAYS ].max if tracking.fetch(:aire)
        if @schedule.time_tracking_cutoff_rule == "before_pay_date" && tracking.fetch(:any)
          days = [ days, @schedule.time_tracking_cutoff_days.to_i + 1 ].max
        end
        [ days, (@scheduled_on - @period_end).to_i ].min
      end
    end

    def lag(date)
      "#{days_after(date)} after the period ended"
    end

    def days_after(date)
      days = (date - @period_end).to_i
      "#{days} #{days == 1 ? 'day' : 'days'}"
    end

    def article(closure)
      closure.in?(Date::DAYNAMES) ? "a #{closure}" : "#{closure}, a bank holiday"
    end

    def fmt(date)
      date.strftime("%a %b %-d, %Y")
    end
  end
end
