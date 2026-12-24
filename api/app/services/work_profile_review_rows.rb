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
  # Covered with no end: the open profile carries on.
  FOREVER = Date.new(9999, 12, 31)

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

  def rows
    @employees.map { |employee| row_for(employee, profiles_by_employee.fetch(employee.id, [])) }
  end

  # Workers whose clocked time from the coverage start through `through`
  # (today, or the first open pay period's end when that is later) can't
  # all be paid: a day no confirmed, reviewed profile covers, or a legal
  # workweek split between profiles payroll can't price together. Returns
  # [[employee, first problem date], ...]. Go-live readiness uses this with
  # for_go_live, the same inputs the page uses, so they agree.
  def coverage_gaps(through: [ @today, open_period_end ].compact.max)
    @employees.filter_map do |employee|
      start = [ @coverage_start, employee.hire_date ].compact.max
      finish = [ through, start ].max
      profiles = profiles_by_employee.fetch(employee.id, [])
      gap = covered_until(employee, profiles, start)
      split = split_workweek(profiles, from: workweek_start(start), through: finish)
      problem = [ (gap if gap <= finish), split&.last&.effective_on ].compact.min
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

  def usage
    @usage ||= WorkProfileUsage.new(company: @company, employee_ids: @employees.map(&:id), calendar: @calendar)
  end

  def row_for(employee, profiles)
    latest = profiles.last
    floor = earliest_start(employee, latest)
    required_from = [ @coverage_start, employee.hire_date ].compact.max
    covered_until = covered_until(employee, profiles, required_from)
    default_on = default_start(floor, latest)
    status, reason = status_for(employee, profiles, latest, required_from, covered_until)
    target = nil

    if (held = held_back_note(employee, profiles))
      # A profile that only adds days at the end can't undo a handover
      # earlier in the history, so this row needs a date correction first.
      status = "needs_confirmation"
      reason = [ reason, held ].compact.join(" ")
      fixable = false
    elsif status == "confirmed"
      fixable = false
    elsif default_on <= covered_until
      fixable = true
    elsif (target = in_place_target(employee, profiles, covered_until))
      fixable = true
      reason = [ reason, "Confirm this profile to keep its start date of #{label(target.effective_on)}." ].compact.join(" ")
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

  # The hard floor. A new profile must start after every existing one, open
  # or ended, so it never overlaps history. With no history, the hire date.
  def earliest_start(employee, latest)
    return employee.hire_date unless latest

    (latest.ends_on || latest.effective_on) + 1.day
  end

  # The open pay period's first workweek, but never before the floor. A
  # profile that follows another one, open or ended, starts on a workweek
  # boundary, so one legal workweek is never split between two profiles.
  def default_start(floor, latest)
    start = [ floor, @coverage_start ].compact.max
    return start unless latest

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
    return unless profile && confirmable?(employee, profile) && usage.used?(profile)

    "Committed payroll or approved time already used this profile, so it can't be confirmed where it stands."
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

  def held_back_note(employee, profiles)
    if (split = split_workweek(profiles, from: workweek_start(@coverage_start)))
      split_note(*split)
    else
      open_period_note(employee, profiles)
    end
  end

  # Two profiles, from the `from` workweek on, where one ends and the next
  # starts inside the same legal workweek (adjacent or with days between)
  # and they differ in a way payroll can't price inside one workweek: pay
  # basis, exempt or straight time against overtime, or any salaried split.
  # The hours worksheet scans all 7 days of a workweek and blocks
  # mixed_pay_basis_workweek and mixed_exemption_workweek; salary time
  # allocation needs one profile per workweek.
  def split_workweek(profiles, from:, through: FOREVER)
    profiles.each_cons(2) do |before, after|
      next unless before.ends_on

      week = workweek_start(after.effective_on)
      next if week == after.effective_on
      next unless workweek_start(before.ends_on) == week
      next if week < from || week > through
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

  # The open pay period's legal workweeks, as payroll reads them:
  # - PayrollTimeAllocationService refuses a salaried worker (confirmed
  #   salary profile on the period's last day) when more than one profile
  #   overlaps them, even when the change falls on a workweek boundary;
  # - the hours worksheet suppresses pay when hourly and contractor days
  #   meet in one pay period (unsupported_pay_basis).
  def open_period_note(employee, profiles)
    return unless @open_period

    range = workweek_start(@open_period.start_date)..(workweek_start(@open_period.end_date) + 6.days)
    overlapping = profiles.select { |profile| profile.effective_on <= range.end && (profile.ends_on.nil? || profile.ends_on >= range.begin) }
    return if overlapping.size < 2

    last_day = overlapping.find { |profile| profile.effective_on <= @open_period.end_date && (profile.ends_on.nil? || profile.ends_on >= @open_period.end_date) }
    salaried = employee.employment_type == "salary" && last_day&.confirmed? && last_day.pay_basis == "salary"
    bases = overlapping.map(&:pay_basis)
    hourly_and_contractor = bases.include?("hourly") && bases.include?("contractor")
    return unless salaried || hourly_and_contractor

    "The work profile changes inside the open pay period (#{label(@open_period.start_date)} to #{label(@open_period.end_date)}), " \
      "and payroll can't calculate #{salaried ? 'a salaried worker' : 'hourly and contractor time'} across that change. " \
      "Start the change on or after the next pay period's first workweek (#{label(range.end + 1.day)}), or handle this pay period manually."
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
