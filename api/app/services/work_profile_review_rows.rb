# frozen_string_literal: true

# One row per active worker for the bulk work profiles page: their status,
# the earliest date a new profile may start, a suggested start date, and a
# suggested profile. Nothing here writes.
#
# "Confirmed" follows what the native hours worksheet needs before it will
# price time (Timekeeping::NativeHoursWorksheetPreview, read-only here): every
# day from the open pay period's first workweek onward is covered by a
# confirmed profile whose overtime status was reviewed, and the open profile
# matches the worker's current pay type.
class WorkProfileReviewRows
  OPEN_STATUSES = %w[draft calculated approved].freeze
  STANDARD_SCHEDULE = {
    "sunday" => 0, "monday" => 8, "tuesday" => 8, "wednesday" => 8,
    "thursday" => 8, "friday" => 8, "saturday" => 0
  }.freeze
  # Covered with no end: the open profile carries on.
  FOREVER = Date.new(9999, 12, 31)

  attr_reader :coverage_start, :open_period_start

  def initialize(company:, employees:, today: PayrollBusinessClock.today)
    @company = company
    @employees = employees
    @today = today
    @open_period_start = earliest_open_period&.start_date
    # The first day the worksheet will look at: the start of the legal
    # workweek holding the open pay period's first day. With no pay period
    # open, the start of today's workweek, so a new profile never splits it.
    @coverage_start = workweek_start(@open_period_start || @today)
  end

  def rows
    profiles = EmployeeWorkProfile.where(employee_id: @employees.map(&:id))
      .includes(:confirmed_by)
      .order(:effective_on, :id)
      .group_by(&:employee_id)
    @employees.map { |employee| row_for(employee, profiles.fetch(employee.id, [])) }
  end

  private

  def row_for(employee, profiles)
    latest = profiles.last
    floor = earliest_start(employee, latest)
    required_from = [ @coverage_start, employee.hire_date ].compact.max
    covered_until = covered_until(employee, profiles, required_from)
    default_on = default_start(floor, latest)
    status, reason = status_for(employee, profiles, latest, required_from, covered_until)
    split_on = split_workweek_on(profiles)
    if split_on
      # A profile that only adds days at the end can't undo a split
      # earlier in the history, so this row needs a date correction first.
      status = "needs_confirmation"
      reason = [ reason, split_note(split_on) ].compact.join(" ")
      fixable = false
    else
      fixable = status != "confirmed" && default_on <= covered_until
      reason = [ reason, unfixable_note(floor, default_on, covered_until) ].compact.join(" ") if status != "confirmed" && !fixable
    end

    {
      employee: employee,
      latest: latest,
      status: status,
      status_reason: reason,
      fixable: fixable,
      earliest_effective_on: floor,
      suggested_effective_on: default_on,
      suggestion: fixable ? suggestion_for(employee, latest, default_on) : nil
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
    profile.confirmed? && profile.overtime_status != "needs_review" &&
      (profile.ends_on.present? || profile.pay_basis == employee.employment_type)
  end

  def status_for(employee, profiles, latest, required_from, covered_until)
    return [ "suggested", "No work profile yet. The suggestion comes from the employee record." ] unless latest
    return [ "confirmed", nil ] if covered_until == FOREVER

    blocking = profiles.find { |profile| profile.effective_on <= covered_until && (profile.ends_on.nil? || profile.ends_on >= covered_until) }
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
    period = @open_period_start ? "the open pay period's first workweek (#{label(required_from)})" : "this workweek (#{label(required_from)})"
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

  # The first day from the coverage start on where one profile takes over
  # from another in the middle of a legal workweek, and the two differ in a
  # way payroll can't price inside one workweek: pay basis, exempt or
  # straight time against overtime, or any salaried split (the hours
  # worksheet blocks mixed_pay_basis_workweek and mixed_exemption_workweek;
  # salary time allocation needs one profile per workweek).
  def split_workweek_on(profiles)
    profiles.each_cons(2) do |before, after|
      next unless before.ends_on && before.ends_on + 1.day == after.effective_on
      next if after.effective_on <= @coverage_start
      next if workweek_start(after.effective_on) == after.effective_on
      next unless mixed?(before, after)

      return after.effective_on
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

  def split_note(split_on)
    week = workweek_start(split_on)
    "Two work profiles split the workweek of #{label(week)}: one ends on #{label(split_on - 1.day)} and the next starts on " \
      "#{label(split_on)}. Payroll can't price a workweek split between them. Correct the profile dates so the change " \
      "starts on a workweek boundary, then confirm."
  end

  # A starting point for the reviewer, never saved on its own. Hourly and
  # contractor workers are always eligible for overtime (contractors are paid
  # straight time). A salaried worker keeps their overtime choice only from a
  # confirmed, reviewed profile; otherwise they start at "needs review" with
  # the exemption details cleared, so someone has to choose.
  def suggestion_for(employee, latest, default_on)
    pay_basis = employee.employment_type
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
      source: "operator_confirmed"
    }
  end

  def earliest_open_period
    scope = PayPeriod.where(company_id: @company.id, status: OPEN_STATUSES, cycle: "regular", run_purpose: "regular",
      correction_status: nil)
    # A practice copy runs its rehearsal periods as parallel runs.
    scope = scope.where(parallel_run: false) unless @company.practice_copy?
    scope.without_training_baselines
      .order(:start_date, :id)
      .first
  end

  # The same weekday arithmetic the hours worksheet uses.
  def workweek_start(date)
    start_weekday = CompanyWorkweek.for_date(@company.id, date)&.starts_on_weekday || 0
    date - ((date.wday - start_weekday) % 7).days
  end

  def label(date)
    date.strftime("%b %-d, %Y")
  end
end
