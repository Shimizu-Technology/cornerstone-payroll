# frozen_string_literal: true

# One row per active worker for the bulk work profiles page: their status,
# the earliest date a new profile may start, a suggested start date, and a
# suggested profile. Nothing here writes.
#
# "Confirmed" follows what payroll needs before it will price clocked time,
# read-only here:
# - Timekeeping::NativeHoursWorksheetPreview: every day from the open pay
#   period's first workweek onward is covered by a confirmed profile whose
#   overtime status was reviewed, the open profile matches the worker's
#   current pay type, no legal workweek mixes pay bases or exempt and
#   overtime days, and no pay period mixes hourly and contractor days;
# - PayrollTimeAllocationService: a salaried worker has one profile across
#   the open pay period's legal workweeks.
#
# A row is fixed one of two ways. Usually a new profile replaces the open
# one from a workweek boundary ("replace"). When that can't cover the gap,
# for example a profile copied at go-live that starts on the first day that
# needs covering, the unconfirmed profile itself is confirmed with its start
# date kept ("confirm_existing"), unless payroll or time review already
# relied on it (WorkProfileUsage).
class WorkProfileReviewRows
  OPEN_STATUSES = %w[draft calculated approved].freeze
  STANDARD_SCHEDULE = {
    "sunday" => 0, "monday" => 8, "tuesday" => 8, "wednesday" => 8,
    "thursday" => 8, "friday" => 8, "saturday" => 0
  }.freeze
  # A shift's effective work dates: its latest correction's, else its own.
  WORKED_FROM_SQL = "COALESCE(latest_correction.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date)"
  PAY_BASIS_ORDER = %w[salary hourly contractor].freeze
  # Covered with no end: the open profile carries on.
  FOREVER = Date.new(9999, 12, 31)
  # A profile as it would stand after a proposed action, for checking that
  # the action leaves nothing payroll still refuses.
  Proposed = Struct.new(:effective_on, :ends_on, :pay_basis, :overtime_status, :confirmed, keyword_init: true) do
    def self.from(profile, **changes)
      new(effective_on: profile.effective_on, ends_on: profile.ends_on, pay_basis: profile.pay_basis,
        overtime_status: profile.overtime_status, confirmed: profile.confirmed?, **changes)
    end

    def confirmed? = confirmed
  end

  attr_reader :coverage_start, :open_period_start, :go_live_effective_on

  # The rows for a company as the Work profiles page shows them. While the
  # company has an applied, not yet approved go-live review, the page uses
  # exactly the inputs go-live readiness uses (for_go_live), so a row the
  # page calls confirmed never leaves readiness blocked.
  def self.for_company(company:, employees:, today: PayrollBusinessClock.today)
    review = company.payroll_go_live_review
    return for_go_live(review, employees: employees, today: today) if review&.setup_applied? && !review.approved?

    new(company: company, employees: employees, today: today)
  end

  # Go-live inputs: coverage from the go-live date itself (even mid-workweek;
  # nothing before it is required), and the successor's parallel comparison
  # runs count as open pay periods, because it runs only those until the
  # review is approved.
  def self.for_go_live(review, employees:, today: PayrollBusinessClock.today)
    new(company: review.company, employees: employees, today: today, parallel_runs: true, coverage_from: review.effective_on)
  end

  # parallel_runs: count parallel comparison runs as open pay periods (a
  # practice copy always does). coverage_from: require coverage from this
  # date instead of the open pay period's first workweek.
  def initialize(company:, employees:, today: PayrollBusinessClock.today, parallel_runs: false, coverage_from: nil)
    @company = company
    @parallel_runs = parallel_runs
    @go_live_effective_on = coverage_from
    @employees = employees
    @today = today
    @calendar = CompanyWorkweekCalendar.new(company.id)
    @open_period = earliest_open_period
    @open_period_start = @open_period&.start_date
    # The first day the worksheet will look at: the start of the legal
    # workweek holding the open pay period's first day. With no pay period
    # open, the start of today's workweek, so a new profile never splits it.
    @coverage_start = coverage_from || workweek_start(@open_period_start || @today)
  end

  def open_period_end
    @open_period&.end_date
  end

  # Two passes so the usage read (committed payroll and approved shifts)
  # runs once, and only for the workers whose row reaches the in-place
  # check: none when a replacement clears every row.
  def rows
    plans = @employees.map { |employee| plan_for(employee, profiles_by_employee.fetch(employee.id, [])) }
    ids = plans.select { |plan| plan[:needs_usage] }.map { |plan| plan[:employee].id }
    @usage = WorkProfileUsage.new(company: @company, employee_ids: ids, calendar: @calendar) if ids.any?
    plans.map { |plan| row_from(plan) }
  end

  # Workers whose clocked time from the coverage start through `through`
  # (today, or the first open pay period's end when that is later) can't
  # all be paid: a day no confirmed, reviewed profile covers, or a hold the
  # page shows too (held_back: a legal workweek split between profiles
  # payroll can't price together, or a change inside the open pay period
  # payroll refuses), so one rule decides both. Returns [[employee, first problem date],
  # ...]. Go-live readiness uses this with for_go_live, the same inputs the
  # page uses, so they agree.
  def coverage_gaps(through: [ @today, open_period_end ].compact.max)
    @employees.filter_map do |employee|
      start = [ @coverage_start, employee.hire_date ].compact.max
      finish = [ through, start ].max
      profiles = profiles_by_employee.fetch(employee.id, [])
      gap = covered_until(employee, profiles, start)
      held = held_back(employee, profiles, from: start, through: finish)
      problem = [ (gap if gap <= finish), held&.fetch(:on) ].compact.min
      [ employee, problem ] if problem
    end
  end

  private

  def profiles_by_employee
    @profiles_by_employee ||= EmployeeWorkProfile.where(employee_id: @employees.map(&:id))
      .includes(:confirmed_by)
      .order(:effective_on, :id)
      .group_by(&:employee_id)
  end

  # Set by rows for the workers that need it.
  def usage
    @usage || raise(ArgumentError, "usage was not loaded for this row")
  end

  # Everything about a row that needs no usage read, including the
  # preferred action (replace) and whether the row still needs the
  # in-place check after it.
  def plan_for(employee, profiles)
    latest = profiles.last
    floor = earliest_start(employee, latest)
    required_from = [ @coverage_start, employee.hire_date ].compact.max
    covered_until = covered_until(employee, profiles, required_from)
    default_on = default_start(floor, latest)
    status, reason = status_for(employee, profiles, latest, required_from, covered_until)
    held = held_back_note(employee, profiles, from: required_from)
    open = !held && status != "confirmed"
    replace = replace_candidate(employee, profiles, latest, default_on, covered_until, required_from) if open
    blocking = blocking_profile(profiles, covered_until) if open && (replace.nil? || replace[:after])
    {
      employee: employee, profiles: profiles, latest: latest, floor: floor, required_from: required_from, covered_until: covered_until,
      default_on: default_on, status: status, reason: reason, held: held, replace: replace,
      needs_usage: blocking.present? && confirmable?(employee, blocking)
    }
  end

  def row_from(plan)
    employee, profiles, latest, floor, covered_until, default_on, status, reason, held, replace =
      plan.values_at(:employee, :profiles, :latest, :floor, :covered_until, :default_on, :status, :reason, :held, :replace)
    target = nil

    if held
      # A profile that only adds days at the end can't undo a handover
      # earlier in the history, so this row needs a date correction first.
      status = "needs_confirmation"
      reason = [ reason, held ].compact.join(" ")
      fixable = false
    elsif status == "confirmed"
      fixable = false
    elsif replace && replace[:after].nil?
      # The preferred action clears the row; nothing else is checked.
      fixable = true
    elsif (candidates = [ replace, in_place_candidate(employee, profiles, covered_until, plan[:required_from]) ].compact).any?
      # The first action whose result payroll accepts; if none, the reason
      # for the preferred one.
      chosen = candidates.find { |candidate| candidate[:after].nil? }
      if chosen
        fixable = true
        target = chosen[:target]
        reason = [ reason, "Confirm this profile to keep its start date of #{label(target.effective_on)}." ].compact.join(" ")
      else
        fixable = false
        reason = [ reason, candidates.first[:refusal] ].compact.join(" ")
      end
    else
      fixable = false
      reason = [ reason, used_note(employee, profiles, covered_until), unfixable_note(floor, default_on, covered_until) ].compact.join(" ")
    end

    {
      employee: employee,
      latest: latest,
      status: status,
      status_reason: reason,
      fixable: fixable,
      mode: target ? "confirm_existing" : "replace",
      profile_id: target&.id,
      earliest_effective_on: target ? target.effective_on : floor,
      suggested_effective_on: target ? target.effective_on : default_on,
      suggestion: if !fixable then nil
                  elsif target then suggestion_for(employee, target, target.effective_on, in_place: true)
                  else suggestion_for(employee, latest, default_on)
                  end
    }
  end

  # The actions that would cover the gap, in order of preference, each with
  # the hold payroll would still apply afterwards (after: nil when none).
  # The second is checked only when the first is missing or held:
  # 1. replace from the suggested workweek boundary: a fresh profile from
  #    the employee record, with the history before it left as it is;
  # 2. confirm the blocking profile where it stands (a go-live copy that
  #    starts on the first day needing coverage, or when a replacement
  #    would itself be held, such as a second salary profile inside the
  #    open pay period's workweeks).
  def replace_candidate(employee, profiles, latest, default_on, covered_until, required_from)
    return unless default_on <= covered_until

    after = held_back_note(employee, replaced(employee, profiles, latest, default_on), from: required_from)
    { target: nil, after: after, refusal: "A new profile from #{label(default_on)} wouldn't clear this: #{after}" }
  end

  def in_place_candidate(employee, profiles, covered_until, required_from)
    target = in_place_target(employee, profiles, covered_until)
    return unless target

    after = held_back_note(employee, confirmed_in_place(profiles, target), from: required_from)
    { target: target, after: after, refusal: "Confirming this profile as it stands wouldn't clear this: #{after}" }
  end

  # The profiles after a "replace" from `effective_on`: the open one closes
  # the day before (EmployeeWorkProfileChangeService), and a confirmed
  # profile on the worker's current pay type follows.
  def replaced(employee, profiles, latest, effective_on)
    suggestion = suggestion_for(employee, latest, effective_on)
    kept = profiles.map { |profile| Proposed.from(profile, **(profile.ends_on ? {} : { ends_on: effective_on - 1.day })) }
    kept + [ Proposed.new(effective_on: effective_on, ends_on: nil, pay_basis: suggestion[:pay_basis],
      overtime_status: suggestion[:overtime_status], confirmed: true) ]
  end

  # The profiles after `target` is confirmed where it stands.
  def confirmed_in_place(profiles, target)
    profiles.map { |profile| profile.equal?(target) ? Proposed.from(profile, confirmed: true) : Proposed.from(profile) }
  end

  # The hard floor. A new profile must start after every existing one, open
  # or ended, so it never overlaps history. With no history, the hire date.
  def earliest_start(employee, latest)
    return employee.hire_date unless latest

    (latest.ends_on || latest.effective_on) + 1.day
  end

  # The open pay period's first workweek, but never before the floor. A
  # profile that follows another one, open or ended, starts on a workweek
  # boundary, so one legal workweek is never split between two profiles.
  # With a mid-workweek go-live date, that is the go-live workweek's start
  # (Sep 27 for a Thursday Oct 1), so an older profile is replaced cleanly;
  # a copy starting on the go-live date itself is confirmed in place.
  def default_start(floor, latest)
    return [ floor, @coverage_start ].compact.max unless latest

    start = [ floor, workweek_start(@coverage_start) ].compact.max
    week_start = workweek_start(start)
    week_start == start ? start : week_start + 7.days
  end

  # The first day from `from` that no usable profile covers, or FOREVER.
  # Usable: confirmed, with a reviewed overtime status; the open profile must
  # also match the worker's current pay type.
  def covered_until(employee, profiles, from)
    cursor = from
    profiles.each do |profile|
      next if profile.ends_on && profile.ends_on < cursor
      break if profile.effective_on > cursor
      break unless usable?(employee, profile)

      cursor = profile.ends_on ? profile.ends_on + 1.day : FOREVER
      break if cursor == FOREVER
    end
    cursor
  end

  def usable?(employee, profile)
    profile.confirmed? && profile.overtime_status != "needs_review" && pay_type_fits?(employee, profile)
  end

  def pay_type_fits?(employee, profile)
    profile.ends_on.present? || profile.pay_basis == employee.employment_type
  end

  def blocking_profile(profiles, covered_until)
    profiles.find { |profile| profile.effective_on <= covered_until && (profile.ends_on.nil? || profile.ends_on >= covered_until) }
  end

  # The profile holding back coverage, when confirming it where it stands
  # fixes the gap: it still needs confirmation or review, its pay type fits,
  # and nothing has relied on it yet.
  def in_place_target(employee, profiles, covered_until)
    profile = blocking_profile(profiles, covered_until)
    return unless profile && confirmable?(employee, profile)
    return if usage.used?(profile)

    profile
  end

  def confirmable?(employee, profile)
    (!profile.confirmed? || profile.overtime_status == "needs_review") && pay_type_fits?(employee, profile)
  end

  def used_note(employee, profiles, covered_until)
    profile = blocking_profile(profiles, covered_until)
    return unless profile && confirmable?(employee, profile) && (use = usage.use_of(profile))

    "This profile can't be confirmed where it stands: #{WorkProfileUsage.refusal(use)}."
  end

  def status_for(employee, profiles, latest, required_from, covered_until)
    return [ "suggested", "No work profile yet. The suggestion comes from the employee record." ] unless latest
    return [ "confirmed", nil ] if covered_until == FOREVER

    blocking = blocking_profile(profiles, covered_until)
    reason = if blocking.nil? && latest.ends_on && latest.ends_on < covered_until
      "The last work profile ended on #{label(latest.ends_on)}."
    elsif blocking.nil?
      first_after = profiles.find { |profile| profile.effective_on > covered_until }
      gap_note(covered_until, first_after&.effective_on, required_from)
    elsif !blocking.confirmed?
      "This profile was set up but never confirmed."
    elsif blocking.overtime_status == "needs_review"
      "Overtime status still needs review."
    else
      "The employee record now says #{employee.employment_type}, but the work profile says #{blocking.pay_basis}."
    end
    [ "needs_confirmation", reason ]
  end

  def gap_note(gap_start, next_start, required_from)
    period = if @go_live_effective_on then "the go-live date (#{label(required_from)})"
    elsif @open_period_start then "the open pay period's first workweek (#{label(required_from)})"
    else "this workweek (#{label(required_from)})"
    end
    if next_start && gap_start == required_from
      "The work profile starts on #{label(next_start)}, after #{period}. Clocked hours before #{label(next_start)} can't be paid."
    else
      "No work profile covers #{label(gap_start)}#{next_start ? " to #{label(next_start - 1.day)}" : ''}, so those clocked hours can't be paid."
    end
  end

  # Cites the date that decides it: the floor, or the next workweek start
  # when the floor falls mid-workweek.
  def unfixable_note(floor, default_on, covered_until)
    earliest = if default_on > floor
      "on a workweek boundary, so no earlier than #{label(default_on)}"
    else
      "on #{label(floor)} or later"
    end
    "A new profile here can only start #{earliest}, so it can't cover #{label(covered_until)}. " \
      "The existing profile's dates need correcting first."
  end

  # from: the row's first required day (the coverage start, or a later
  # hire date), the same lower bound coverage_gaps gives readiness.
  def held_back_note(employee, profiles, from:)
    held_back(employee, profiles, from: from)&.fetch(:note)
  end

  # What holds a worker back however their coverage gaps are fixed, as
  # { note:, on: (the first date it affects) }, or nil. The page and
  # coverage_gaps (go-live readiness) both read this. Only workweeks that
  # overlap from..through count: the page looks from the row's first
  # required day on
  # with no end, so it flags a later change early; readiness looks only at
  # its own window, so a change scheduled months later doesn't block it.
  def held_back(employee, profiles, from:, through: FOREVER)
    if (split = split_workweek(profiles, from: from, through: through))
      { note: split_note(*split), on: split.last.effective_on }
    elsif (hold = open_period_hold(employee, profiles, from: from, through: through))
      { note: open_period_note(hold), on: hold[:changes_on] }
    end
  end

  # Two profiles, from the `from` workweek on, where one ends and the next
  # starts inside the same legal workweek (adjacent or with days between)
  # and they differ in a way payroll can't price inside one workweek: pay
  # basis, exempt or straight time against overtime, or any salaried split.
  # The hours worksheet scans all 7 days of a workweek and blocks
  # mixed_pay_basis_workweek and mixed_exemption_workweek; salary time
  # allocation needs one profile per workweek.
  def split_workweek(profiles, from:, through:)
    profiles.each_cons(2) do |before, after|
      next unless before.ends_on

      week = workweek_start(after.effective_on)
      next if week == after.effective_on
      next unless workweek_start(before.ends_on) == week
      next if week + 6.days < from || week > through
      next unless mixed?(before, after)

      return [ before, after ]
    end
    nil
  end

  def mixed?(before, after)
    before.pay_basis != after.pay_basis || straight_time?(before) != straight_time?(after) ||
      before.pay_basis == "salary"
  end

  def straight_time?(profile)
    profile.overtime_status == "exempt" || profile.pay_basis == "contractor"
  end

  def split_note(before, after)
    week = workweek_start(after.effective_on)
    "Two work profiles split the workweek of #{label(week)}: one ends on #{label(before.ends_on)} and the next starts on " \
      "#{label(after.effective_on)}. Payroll can't price a workweek split between them. Correct the profile dates so the change " \
      "starts on a workweek boundary, then confirm."
  end

  # The open pay period, as payroll reads it:
  # - PayrollTimeAllocationService refuses a salaried worker (salary
  #   profile on the period's last day, once confirmed) when more than one
  #   profile overlaps the period's legal workweeks, even when the change
  #   falls on a workweek boundary. Those workweeks follow the period's
  #   pinned workweek (PayPeriod#resolved_company_workweek), as allocation
  #   does;
  # - when the profile changes inside the period's workweeks, the clocked
  #   days the hours worksheet reads (worksheet_dates) must all fall under
  #   one pay basis (the worksheet's unsupported_pay_basis), and that basis
  #   must be the one Timekeeping::NativePayApply pays at the period end
  #   (Employee#payroll_compensation_on(end date).employment_type, its
  #   pay_basis_changed check). Profiles with no clocked day don't count:
  #   an hourly profile ending Dec 19 and a contractor one from Dec 20, with
  #   time only from Dec 21, price as contractor time alone. A salary
  #   profile on a clocked day is held the same way (the worksheet prices
  #   hourly and hourly-contractor time only).
  # Returns { salaried:, bases:, changes_on: (the first later profile's
  # start), next_start: } or nil.
  def open_period_hold(employee, profiles, from:, through:)
    return unless @open_period

    range = workweek_start(@open_period.start_date)..(workweek_start(@open_period.end_date) + 6.days)
    salary_range = allocation_range
    return if [ range.end, salary_range.end ].max < from || [ range.begin, salary_range.begin ].min > through

    salary_overlapping = overlapping(profiles, salary_range)
    last_day = salary_overlapping.find { |profile| covers?(profile, @open_period.end_date) }
    # Confirmed or not: the period-end profile has to be confirmed before
    # payroll prices the time, and then the allocation refuses, so the hold
    # shows now rather than after a confirm.
    salaried = salary_overlapping.size > 1 && employee.employment_type == "salary" && last_day&.pay_basis == "salary"
    bases = salaried ? [] : worked_hold_bases(employee, profiles, range)
    return unless salaried || bases.any?

    changed = (salaried ? salary_overlapping : overlapping(profiles, range)).second
    { salaried: salaried, bases: bases, changes_on: changed.effective_on, next_start: (salaried ? salary_range : range).end + 1.day }
  end

  # PayrollTimeAllocationService#full_range: the period's workweeks by the
  # weekday of its pinned workweek, or the one in force on its first day.
  def allocation_range
    @allocation_range ||= begin
      weekday = (@open_period.company_workweek || @calendar.workweek_on(@open_period.start_date))&.starts_on_weekday || 0
      snap = ->(date) { date - ((date.wday - weekday) % 7).days }
      snap.call(@open_period.start_date)..(snap.call(@open_period.end_date) + 6.days)
    end
  end

  def overlapping(profiles, range)
    profiles.select { |profile| profile.effective_on <= range.end && (profile.ends_on.nil? || profile.ends_on >= range.begin) }
  end

  def covers?(profile, date)
    profile.effective_on <= date && (profile.ends_on.nil? || profile.ends_on >= date)
  end

  # The pay bases that keep a profile change from being paid as clocked
  # time (the worked bases plus the period-end basis), or [] when the
  # worksheet and NativePayApply would accept it.
  def worked_hold_bases(employee, profiles, range)
    return [] unless overlapping(profiles, range).size > 1

    worked = worksheet_dates(employee).filter_map { |date| profiles.find { |profile| covers?(profile, date) }&.pay_basis }.uniq
    return [] if worked.empty?

    paid_as = employee.payroll_compensation_on(@open_period.end_date).employment_type
    return [] if worked == [ paid_as ]

    PAY_BASIS_ORDER.select { |basis| (worked + [ paid_as ]).include?(basis) }
  end

  # The clocked days the hours worksheet reads for a worker
  # (Timekeeping::NativeHoursWorksheetPreview): only workweeks holding a
  # clocked day inside the pay period, and in those, every clocked day from
  # the workweek's start through the period's end.
  def worksheet_dates(employee)
    dates = worked_dates.fetch(employee.id, [])
    period = @open_period.start_date..@open_period.end_date
    weeks = dates.select { |date| period.cover?(date) }.to_set { |date| workweek_start(date) }
    dates.select { |date| date <= period.end && weeks.include?(workweek_start(date)) }
  end

  # Each worker's clocked work dates from the open pay period's first
  # workweek through its end, read once per page, as the day projection
  # reads them (Timekeeping::NativeDayProjection,
  # PolicyEvaluator.affected_work_dates): every shift not undone and not
  # settled by a current denial, on its latest corrected dates; an open
  # shift runs to today, and a shift ending exactly at midnight doesn't
  # touch the next day.
  def worked_dates
    @worked_dates ||= begin
      scan = workweek_start(@open_period.start_date)..@open_period.end_date
      TimekeepingShift.not_undone
        .joins("JOIN timekeeping_clock_subjects cs ON cs.id = timekeeping_shifts.clock_subject_id " \
          "AND cs.company_id = timekeeping_shifts.company_id")
        .joins("LEFT JOIN LATERAL (" \
          "SELECT c.id, c.corrected_clock_in_work_date, c.corrected_clock_out_work_date, c.corrected_clocked_out_at " \
          "FROM timekeeping_shift_corrections c " \
          "WHERE c.company_id = timekeeping_shifts.company_id AND c.shift_id = timekeeping_shifts.id " \
          "ORDER BY c.revision_number DESC, c.id DESC LIMIT 1) latest_correction ON TRUE")
        .where(company_id: @company.id)
        .where("cs.employee_id IN (:ids)", ids: @employees.map(&:id).presence || [ 0 ])
        .where("COALESCE(latest_correction.corrected_clock_in_work_date, timekeeping_shifts.clock_in_work_date) <= :finish " \
          "AND (timekeeping_shifts.clocked_out_at IS NULL OR COALESCE(latest_correction.corrected_clock_out_work_date, " \
          "timekeeping_shifts.clock_out_work_date, latest_correction.corrected_clock_in_work_date, " \
          "timekeeping_shifts.clock_in_work_date) >= :start)", start: scan.begin, finish: scan.end)
        # Settled as unpaid: the shift's latest decision is a denial that
        # still covers its latest correction.
        .where("NOT EXISTS (SELECT 1 FROM timekeeping_shift_review_decisions d " \
          "WHERE d.company_id = timekeeping_shifts.company_id AND d.shift_id = timekeeping_shifts.id " \
          "AND d.review_status = 'denied' AND d.shift_correction_id IS NOT DISTINCT FROM latest_correction.id " \
          "AND NOT EXISTS (SELECT 1 FROM timekeeping_shift_review_decisions later " \
          "WHERE later.company_id = d.company_id AND later.shift_id = d.shift_id AND later.decision_number > d.decision_number))")
        .pluck(Arel.sql("cs.employee_id"), Arel.sql(WORKED_FROM_SQL),
          Arel.sql("COALESCE(latest_correction.corrected_clock_out_work_date, timekeeping_shifts.clock_out_work_date)"),
          Arel.sql("COALESCE(latest_correction.corrected_clocked_out_at, timekeeping_shifts.clocked_out_at)"),
          Arel.sql("timekeeping_shifts.timezone"))
        .group_by(&:first)
        .transform_values do |rows|
          rows.flat_map { |_id, from, out_date, out_at, zone| shift_dates(from, out_date, out_at, zone) }.uniq.sort
        end
    end
  end

  def shift_dates(from, out_date, out_at, zone)
    to = if out_at.nil? then @today
    else
      last = out_date || from
      last > from && out_at.in_time_zone(zone.presence || "Pacific/Guam").seconds_since_midnight.zero? ? last - 1.day : last
    end
    (from..[ from, to ].max).to_a
  end

  def open_period_note(hold)
    what = hold[:salaried] ? "a salaried worker" : "#{hold[:bases].join(' and ')} time"
    "The work profile changes inside the open pay period (#{label(@open_period.start_date)} to #{label(@open_period.end_date)}), " \
      "and payroll can't calculate #{what} across that change. " \
      "Start the change on or after the next pay period's first workweek (#{label(hold[:next_start])}), or handle this pay period manually."
  end

  # A starting point for the reviewer, never saved on its own. Hourly and
  # contractor workers are always eligible for overtime (contractors are paid
  # straight time). A salaried worker keeps their overtime choice only from a
  # confirmed, reviewed profile; otherwise they start at "needs review" with
  # the exemption details cleared, so someone has to choose.
  #
  # in_place: the profile is confirmed where it stands, so its pay type,
  # hours, schedule and timekeeping method stay as they are.
  def suggestion_for(employee, latest, default_on, in_place: false)
    pay_basis = in_place ? latest.pay_basis : employee.employment_type
    salary = pay_basis == "salary"
    same_basis = latest && latest.pay_basis == pay_basis
    trusted = same_basis && latest.confirmed? && latest.overtime_status != "needs_review"
    overtime_status = if !salary then "nonexempt"
    elsif trusted then latest.overtime_status
    else "needs_review"
    end
    keep_exemption = salary && trusted && overtime_status == "exempt"
    keep_coverage = salary && trusted && overtime_status == "nonexempt"

    {
      effective_on: default_on&.iso8601,
      pay_basis: pay_basis,
      overtime_status: overtime_status,
      exemption_category: (latest.exemption_category if keep_exemption),
      exemption_reason: (latest.exemption_reason if keep_exemption),
      standard_weekly_hours: same_basis ? latest.standard_weekly_hours : (salary ? 40 : nil),
      salary_covers_weekly_hours: salary ? ((latest.salary_covers_weekly_hours if keep_coverage) || 40) : nil,
      salary_coverage_reason: (latest.salary_coverage_reason if keep_coverage),
      daily_schedule: same_basis ? latest.daily_schedule.to_h : (salary ? STANDARD_SCHEDULE : {}),
      timekeeping_mode: same_basis ? latest.timekeeping_mode : (salary ? "schedule_with_exceptions" : "manual"),
      source: in_place ? latest.source : "operator_confirmed"
    }
  end

  def earliest_open_period
    scope = PayPeriod.where(company_id: @company.id, status: OPEN_STATUSES, cycle: "regular", run_purpose: "regular",
      correction_status: nil)
    # A practice copy runs its rehearsal periods as parallel runs.
    scope = scope.where(parallel_run: false) unless @parallel_runs || @company.practice_copy?
    scope.without_training_baselines
      .order(:start_date, :id)
      .first
  end

  def workweek_start(date)
    @calendar.start_of(date)
  end

  def label(date)
    date.strftime("%b %-d, %Y")
  end
end
