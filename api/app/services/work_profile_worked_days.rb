# frozen_string_literal: true

# The work dates Timekeeping::NativeDayProjection emits for each worker over
# a range of days, projected or held, with the compensable time on each, read
# for many workers at once. Nothing is locked or written.
#
# Built from the read-only pieces the projection itself uses
# (Timekeeping::ShiftReview#material_snapshot_for_shift builds the same
# values from them, one shift at a time):
# - each shift's effective values come from ShiftReview.effective_shift_proxy_for
#   on its latest correction, its breaks not undone and its exceptions;
# - its dates are PolicyEvaluator.affected_work_dates (the snapshot's
#   full_workday_eval dates), and a date counts when
#   PolicyEvaluator.shift_compensable_time_on_day finds time on it, or it is
#   the clock-in day of a shift with none;
# - a completed shift whose latest decision is a denial still covering its
#   evidence (ShiftReview#decision_currency_for_shifts, the batch seam for
#   decision currency) is settled as unpaid: it adds no time, and a day only
#   such shifts touch isn't emitted. Open shifts and stale denials hold their
#   day, and a held day is priced once approved, so they count;
# - a current native_clock DailyTimeRecord day is always emitted: the
#   projection supersedes it (0h when its time was removed) or holds it.
#
# Every input loads in a fixed number of queries for all workers, preloaded
# the way the batch seam needs it.
class WorkProfileWorkedDays
  Day = Struct.new(:exact_seconds, :reported_seconds, :settled, keyword_init: true)

  def initialize(company:, employees:, range:, now: Time.current.floor(6))
    @company = company
    @employees = employees
    @range = range
    @now = now
  end

  # { date => Day } for the worker, sorted by date, or nil when the
  # projection can't place their time (AmbiguousCrossDateAllocationError),
  # which payroll refuses as well.
  def for(employee)
    load!
    return nil if @ambiguous.include?(employee.id)

    days = @days.fetch(employee.id, {})
    ledger = @ledger.fetch(employee.id, Set.new)
    emitted = days.reject { |date, day| day.settled && !ledger.include?(date) }
    ledger.each { |date| emitted[date] ||= Day.new(exact_seconds: 0r, reported_seconds: 0, settled: false) }
    emitted.sort.to_h
  end

  private

  def load!
    return if @days

    @days = Hash.new { |hash, id| hash[id] = {} }
    @ambiguous = Set.new
    ids = @employees.map(&:id)
    @ledger = DailyTimeRecord.current.where(company_id: @company.id, employee_id: ids, work_date: @range,
      ledger_key: DailyTimeRecord::NATIVE_CLOCK_LEDGER_KEY).distinct.pluck(:employee_id, :work_date)
      .group_by(&:first).transform_values { |rows| rows.to_set(&:last) }
    employee_by_subject = TimekeepingClockSubject.where(company_id: @company.id, employee_id: ids).pluck(:id, :employee_id).to_h
    shifts = shifts_for(employee_by_subject.keys)
    denied = current_denials(shifts)
    shifts.each { |shift| add_shift(employee_by_subject.fetch(shift.clock_subject_id), shift, denied.include?(shift.id)) }
  end

  # The projection's candidate shifts: not undone, overlapping the range
  # two days either side (NativeDayProjection#project_locked_subject!).
  def shifts_for(subject_ids)
    return [] if subject_ids.empty?

    window_start, = Timekeeping::PolicyEvaluator.guam_day_bounds(@range.begin - 2.days)
    _, window_end = Timekeeping::PolicyEvaluator.guam_day_bounds(@range.end + 2.days)
    TimekeepingShift.not_undone.where(company_id: @company.id, clock_subject_id: subject_ids)
      .overlapping_raw_or_effective_interval(window_start, window_end)
      .includes(:corrections, :breaks, :shift_exceptions, :review_decisions, :work_choice_record)
      .order(:clocked_in_at, :id).to_a
  end

  # Completed shifts whose latest decision is a denial that still covers
  # their evidence. Only those need decision currency; the seam reads the
  # associations it lists preloaded.
  def current_denials(shifts)
    candidates = shifts.select do |shift|
      shift.completed? && shift.review_decisions.max_by { |row| [ row.decision_number, row.id ] }&.review_status == "denied"
    end
    return Set.new if candidates.empty?

    ActiveRecord::Associations::Preloader.new(records: candidates,
      associations: [ :punches, :recovery_events, :work_choice_record, { clock_subject: :employee } ]).call
    Timekeeping::ShiftReview.new.decision_currency_for_shifts(company: @company, shifts: candidates, now: @now)
      .select { |_id, current| current }.keys.to_set
  end

  def add_shift(employee_id, shift, settled)
    correction = shift.corrections.max_by { |row| [ row.revision_number, row.id ] }
    breaks = shift.breaks.reject(&:undone?).sort_by { |row| [ row.started_at, row.id ] }
    exceptions = shift.shift_exceptions.sort_by { |row| [ row.recorded_at, row.id ] }
    proxy = Timekeeping::ShiftReview.effective_shift_proxy_for(shift, correction, breaks: breaks, exceptions: exceptions)
    # ShiftReview#effective_shift_values: the corrected seconds, else the
    # shift's own as of now.
    worked = correction ? correction.corrected_worked_seconds : Timekeeping::PolicyEvaluator.effective_worked_seconds(shift, now: @now, breaks: breaks)

    Timekeeping::PolicyEvaluator.affected_work_dates(proxy, now: @now, breaks: breaks).each do |date|
      next unless @range.cover?(date)

      slice = Timekeeping::PolicyEvaluator.shift_compensable_time_on_day(proxy, work_date: date, now: @now, breaks: breaks)
      next unless slice.exact_seconds.positive? || slice.reported_seconds.positive? ||
        (date == proxy.clock_in_work_date && worked.to_i.zero?)

      day = (@days[employee_id][date] ||= Day.new(exact_seconds: 0r, reported_seconds: 0, settled: true))
      next if settled

      day.settled = false
      day.exact_seconds += slice.exact_seconds
      day.reported_seconds += slice.reported_seconds.round
    end
  rescue Timekeeping::PolicyEvaluator::AmbiguousCrossDateAllocationError
    @ambiguous << employee_id
  end
end
