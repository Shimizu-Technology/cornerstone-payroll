# frozen_string_literal: true

# Whether payroll or time review already relied on a work profile's dates.
# A profile someone relied on is never rewritten in place: a person adds a
# replacement profile instead, or undoes the approval, so what was paid or
# approved stays explained.
#
# Relied on means either of these touched a date the profile covers:
# - a committed paycheck for the worker, over its pay period's legal
#   workweeks (salary time allocation and the hours worksheet both read the
#   whole workweek);
# - a shift whose current review decision is an approval, on the work dates
#   that decision approved or the shift's current corrected dates (the
#   decision's metadata records the profile's classification). A decision
#   later superseded (undone, denied, sent back) or a shift undone no
#   longer counts, so undoing the approval reopens the profile.
#
# One exception, for a profile copied at go-live (source
# "production_migration"): an approval that recorded the copy's own pay
# basis doesn't count. Confirming the copy changes the approval's material
# evidence (Timekeeping::ShiftReview fingerprints the work profile), so the
# shift needs approving again before payroll can commit it
# (PayrollSourceFreshness). Without this, approving time on the go-live day
# before confirming its copy would leave no repair: a replacement can't
# start on the copy's first day.
class WorkProfileUsage
  GO_LIVE_COPY_SOURCE = "production_migration"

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

  Approval = Data.define(:range, :pay_basis)

  def initialize(company:, employee_ids:, calendar: CompanyWorkweekCalendar.new(company.id))
    @calendar = calendar
    @paid_ranges = PayrollItem.joins(:pay_period)
      .where(employee_id: employee_ids, pay_periods: { company_id: company.id, status: "committed" })
      .distinct.pluck(:employee_id, "pay_periods.start_date", "pay_periods.end_date")
      .group_by(&:first)
      .transform_values { |rows| rows.map { |_id, start, finish| @calendar.start_of(start)..(@calendar.start_of(finish) + 6.days) } }
    @approvals = current_approvals(company, employee_ids)
  end

  def used?(profile)
    !use_of(profile).nil?
  end

  # Why the profile can't be rewritten: { kind: :paid } or
  # { kind: :approved, on: the first approved date it covers }, or nil.
  def use_of(profile)
    covered = profile.effective_on..(profile.ends_on || WorkProfileReviewRows::FOREVER)
    return { kind: :paid } if @paid_ranges.fetch(profile.employee_id, []).any? { |range| overlap?(range, covered) }

    go_live_copy = profile.source == GO_LIVE_COPY_SOURCE
    dates = @approvals.fetch(profile.employee_id, []).filter_map do |approval|
      next unless overlap?(approval.range, covered)
      next if go_live_copy && approval.pay_basis == profile.pay_basis

      [ approval.range.begin, covered.begin ].max
    end
    { kind: :approved, on: dates.min } if dates.any?
  end

  # The refusal for a profile someone relied on, saying what to do.
  def self.refusal(use)
    if use[:kind] == :approved
      "Approved time on #{use[:on].strftime('%b %-d, %Y')} already used this profile. Undo that approval in time review " \
        "and confirm again, or add a new profile instead"
    else
      "Committed payroll already used this profile. Add a new profile instead"
    end
  end

  private

  def overlap?(range, covered)
    range.begin <= covered.end && range.end >= covered.begin
  end

  # Each shift whose current decision is an approval, with its work dates
  # from clock-in date to clock-out date (an overnight shift touches both),
  # read two ways and both counted:
  # - the dates the decision approved: its own correction
  #   (shift_correction_id), or the shift's original dates when it approved
  #   revision 0. A later correction doesn't erase what was approved;
  # - the shift's current dates: its latest correction, picked the way
  #   Timekeeping::TodayAttention does (highest revision), else its own.
  def current_approvals(company, employee_ids)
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
      .where("s.status NOT IN (:uncounted)", uncounted: TimekeepingShift::UNCOUNTED_STATUSES)
      # The shift's current decision: nothing later supersedes it.
      .where("NOT EXISTS (SELECT 1 FROM timekeeping_shift_review_decisions later " \
        "WHERE later.company_id = timekeeping_shift_review_decisions.company_id " \
        "AND later.shift_id = timekeeping_shift_review_decisions.shift_id " \
        "AND later.decision_number > timekeeping_shift_review_decisions.decision_number)")
      # Spelled out rather than COALESCE so the employee_id index applies.
      .where("timekeeping_shift_review_decisions.employee_id IN (:ids) OR " \
        "(timekeeping_shift_review_decisions.employee_id IS NULL AND cs.employee_id IN (:ids))", ids: employee_ids)
      .distinct
      .pluck(
        Arel.sql("COALESCE(timekeeping_shift_review_decisions.employee_id, cs.employee_id)"),
        Arel.sql("timekeeping_shift_review_decisions.metadata ->> 'work_profile_pay_basis'"),
        *WORK_DATE_COLUMNS
      )
    rows.group_by(&:first).transform_values do |entries|
      entries.flat_map do |_id, pay_basis, *dates|
        dates.each_slice(2).map { |from, to| Approval.new(range: from..[ from, to ].max, pay_basis: pay_basis) }
      end.uniq
    end
  end
end
