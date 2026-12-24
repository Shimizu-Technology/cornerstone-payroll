# frozen_string_literal: true

# Whether payroll or time review already relied on a work profile's dates.
# A profile someone relied on is never rewritten in place: a person adds a
# replacement profile instead, so what was paid or approved stays explained.
#
# Relied on means either of these touched a date the profile covers:
# - a committed paycheck for the worker, over its pay period's legal
#   workweeks (salary time allocation and the hours worksheet both read the
#   whole workweek);
# - an approved shift for the worker, on the work dates its decision
#   approved or its current corrected dates (the decision's metadata
#   records the profile's classification).
class WorkProfileUsage
  # Clock-in and clock-out work dates, first as the decision approved them
  # (its own correction, else the shift's own), then as the shift stands now
  # (its latest correction, else its own).
  WORK_DATE_COLUMNS = [
    "COALESCE(approved_correction.corrected_clock_in_work_date, s.clock_in_work_date)",
    "COALESCE(approved_correction.corrected_clock_out_work_date, s.clock_out_work_date, " \
      "approved_correction.corrected_clock_in_work_date, s.clock_in_work_date)",
    "COALESCE(latest_correction.corrected_clock_in_work_date, s.clock_in_work_date)",
    "COALESCE(latest_correction.corrected_clock_out_work_date, s.clock_out_work_date, " \
      "latest_correction.corrected_clock_in_work_date, s.clock_in_work_date)"
  ].map { |column| Arel.sql(column) }.freeze

  def initialize(company:, employee_ids:, calendar: CompanyWorkweekCalendar.new(company.id))
    @calendar = calendar
    @paid_ranges = PayrollItem.joins(:pay_period)
      .where(employee_id: employee_ids, pay_periods: { company_id: company.id, status: "committed" })
      .distinct.pluck(:employee_id, "pay_periods.start_date", "pay_periods.end_date")
      .group_by(&:first)
      .transform_values { |rows| rows.map { |_id, start, finish| @calendar.start_of(start)..(@calendar.start_of(finish) + 6.days) } }
    @approved_ranges = approved_shift_ranges(company, employee_ids)
  end

  def used?(profile)
    covered = profile.effective_on..(profile.ends_on || WorkProfileReviewRows::FOREVER)
    @paid_ranges.fetch(profile.employee_id, []).any? { |range| range.begin <= covered.end && range.end >= covered.begin } ||
      @approved_ranges.fetch(profile.employee_id, []).any? { |range| range.begin <= covered.end && range.end >= covered.begin }
  end

  private

  # Each approved shift's work dates, from clock-in date to clock-out date
  # (an overnight shift touches both), read two ways and both counted:
  # - the dates the decision approved: its own correction
  #   (shift_correction_id), or the shift's original dates when it approved
  #   revision 0. A later correction doesn't erase what was approved; its
  #   metadata still recorded the profile's classification;
  # - the shift's current dates: its latest correction, picked the way
  #   Timekeeping::TodayAttention does (highest revision), else its own.
  # Any approved decision counts, even one later superseded.
  def approved_shift_ranges(company, employee_ids)
    return {} if employee_ids.empty?

    rows = TimekeepingShiftReviewDecision
      .joins("JOIN timekeeping_shifts s ON s.id = timekeeping_shift_review_decisions.shift_id " \
        "AND s.company_id = timekeeping_shift_review_decisions.company_id")
      .joins("LEFT JOIN timekeeping_shift_corrections approved_correction " \
        "ON approved_correction.id = timekeeping_shift_review_decisions.shift_correction_id " \
        "AND approved_correction.company_id = s.company_id AND approved_correction.shift_id = s.id")
      .joins("LEFT JOIN LATERAL (" \
        "SELECT c.corrected_clock_in_work_date, c.corrected_clock_out_work_date FROM timekeeping_shift_corrections c " \
        "WHERE c.company_id = s.company_id AND c.shift_id = s.id ORDER BY c.revision_number DESC, c.id DESC LIMIT 1" \
        ") latest_correction ON TRUE")
      .joins("JOIN timekeeping_clock_subjects cs ON cs.id = timekeeping_shift_review_decisions.clock_subject_id " \
        "AND cs.company_id = timekeeping_shift_review_decisions.company_id")
      .where(company_id: company.id, review_status: "approved")
      # Spelled out rather than COALESCE so the employee_id index applies.
      .where("timekeeping_shift_review_decisions.employee_id IN (:ids) OR " \
        "(timekeeping_shift_review_decisions.employee_id IS NULL AND cs.employee_id IN (:ids))", ids: employee_ids)
      .distinct
      .pluck(
        Arel.sql("COALESCE(timekeeping_shift_review_decisions.employee_id, cs.employee_id)"),
        *WORK_DATE_COLUMNS
      )
    rows.group_by(&:first).transform_values do |entries|
      entries.flat_map { |_id, *dates| dates.each_slice(2).map { |from, to| from..[ from, to ].max } }.uniq
    end
  end
end
