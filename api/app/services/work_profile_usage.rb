# frozen_string_literal: true

# Whether payroll or time review already relied on a work profile's dates.
# A profile someone relied on is never rewritten in place: a person adds a
# replacement profile instead, so what was paid or approved stays explained.
#
# Relied on means either of these touched a date the profile covers:
# - a committed paycheck for the worker, over its pay period's legal
#   workweeks (salary time allocation and the hours worksheet both read the
#   whole workweek);
# - an approved shift review decision for the worker (its metadata records
#   the profile's classification at the time).
class WorkProfileUsage
  def initialize(company:, employee_ids:, calendar: CompanyWorkweekCalendar.new(company.id))
    @calendar = calendar
    @paid_ranges = PayrollItem.joins(:pay_period)
      .where(employee_id: employee_ids, pay_periods: { company_id: company.id, status: "committed" })
      .distinct.pluck(:employee_id, "pay_periods.start_date", "pay_periods.end_date")
      .group_by(&:first)
      .transform_values { |rows| rows.map { |_id, start, finish| @calendar.start_of(start)..(@calendar.start_of(finish) + 6.days) } }
    @approved_dates = TimekeepingShiftReviewDecision.joins(:shift)
      .where(company_id: company.id, employee_id: employee_ids, review_status: "approved")
      .distinct.pluck(:employee_id, "timekeeping_shifts.clock_in_work_date")
      .group_by(&:first)
      .transform_values { |rows| rows.map(&:last) }
  end

  def used?(profile)
    covered = profile.effective_on..(profile.ends_on || WorkProfileReviewRows::FOREVER)
    @paid_ranges.fetch(profile.employee_id, []).any? { |range| range.begin <= covered.end && range.end >= covered.begin } ||
      @approved_dates.fetch(profile.employee_id, []).any? { |date| covered.cover?(date) }
  end
end
