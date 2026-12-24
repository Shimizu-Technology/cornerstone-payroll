# frozen_string_literal: true

# Whether payroll or time review already relied on a work profile's dates.
# A profile someone relied on is never rewritten in place: a person adds a
# replacement profile instead, so what was paid or approved stays explained.
#
# Relied on means either of these touched a date the profile covers:
# - a committed paycheck for the worker, over its pay period's legal
#   workweeks (salary time allocation and the hours worksheet both read the
#   whole workweek);
# - an approved shift for the worker, on any of its effective work dates
#   (its review decision's metadata records the profile's classification).
class WorkProfileUsage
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

  # Each approved shift's work dates, from its effective clock-in date to its
  # effective clock-out date (an overnight shift touches both). Effective
  # means the latest correction's dates when there is one, picked the way
  # Timekeeping::TodayAttention does (highest revision), else the shift's
  # own. Any approved decision counts, even one later superseded: its
  # metadata still recorded the profile's classification.
  def approved_shift_ranges(company, employee_ids)
    TimekeepingShiftReviewDecision
      .joins("JOIN timekeeping_shifts s ON s.id = timekeeping_shift_review_decisions.shift_id " \
        "AND s.company_id = timekeeping_shift_review_decisions.company_id")
      .joins("LEFT JOIN LATERAL (" \
        "SELECT c.corrected_clock_in_work_date, c.corrected_clock_out_work_date FROM timekeeping_shift_corrections c " \
        "WHERE c.company_id = s.company_id AND c.shift_id = s.id ORDER BY c.revision_number DESC, c.id DESC LIMIT 1" \
        ") latest_correction ON TRUE")
      .joins("JOIN timekeeping_clock_subjects cs ON cs.id = timekeeping_shift_review_decisions.clock_subject_id")
      .where(company_id: company.id, review_status: "approved")
      .where("COALESCE(timekeeping_shift_review_decisions.employee_id, cs.employee_id) IN (?)", employee_ids.presence || [ 0 ])
      .distinct
      .pluck(
        Arel.sql("COALESCE(timekeeping_shift_review_decisions.employee_id, cs.employee_id)"),
        Arel.sql("COALESCE(latest_correction.corrected_clock_in_work_date, s.clock_in_work_date)"),
        Arel.sql("COALESCE(latest_correction.corrected_clock_out_work_date, s.clock_out_work_date, " \
          "latest_correction.corrected_clock_in_work_date, s.clock_in_work_date)")
      )
      .group_by(&:first)
      .transform_values { |rows| rows.map { |_id, from, to| from..[ from, to ].max } }
  end
end
