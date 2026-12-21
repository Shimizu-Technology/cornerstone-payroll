# frozen_string_literal: true

# The latest date a late-correction plan may promise to pay a time change by
# (W-F, design section 3.2). PayrollSourceFreshness uses it when a plan is
# recorded and for the status page; Timekeeping::Cutover::FirstNativeCloseVerifier
# uses it to re-check a recorded plan as of the moment it was approved.
#
# The original payday is the pay date of the first later regular payroll, or
# this payroll's pay date stepped one period forward when there is none. That
# is the only deadline today. W-F keeps it wherever it can still be met, and
# allows a later one (the late deadline) only when it can't:
#
#   1. setting off and no confirmation       -> original payday, even if passed
#   2. confirmed, and the payroll that set the
#      original payday is already committed  -> late deadline
#   3. original payday is today or later     -> original payday
#   4. original payday has passed            -> late deadline
#
# Late deadline: the pay date of the earliest later regular payroll that is not
# committed and pays after today; with none, the original payday stepped
# forward by the period length until it is at least MINIMUM_LEAD_DAYS after
# today, and at least one period when the payroll that set the original payday
# is already committed (that payroll can no longer pay the time).
#
# Calendar dates and timestamps are compared separately. "Today" is the Guam
# business date of `as_of`. Which later payrolls count uses the raw `as_of`
# time: created by then and not committed by then.
class PayrollLatePlanDeadline
  MINIMUM_LEAD_DAYS = 7

  attr_reader :pay_period, :as_of

  def initialize(pay_period, confirmed: false, rule_on: false, as_of: Time.current)
    @pay_period = pay_period
    @confirmed = confirmed
    @rule_on = rule_on
    @as_of = as_of
  end

  def today
    @today ||= PayrollBusinessClock.date_for(as_of)
  end

  def latest
    return original_payday if !@rule_on && !@confirmed
    return late_deadline if @confirmed && original_payroll_committed?
    return original_payday if original_payday >= today

    late_deadline
  end

  def original_payday_passed?
    original_payday < today
  end

  # Today's deadline, unchanged: the first later regular payroll's pay date,
  # whatever its status, or this payroll's pay date one period on.
  def original_payday
    @original_payday ||= begin
      following = original_payroll
      following&.pay_date || stepped_payday(1)
    end
  end

  def late_deadline
    @late_deadline ||= begin
      later = later_regular_payrolls
        .where("pay_periods.created_at <= ?", as_of)
        .where("(pay_periods.committed_at IS NOT NULL AND pay_periods.committed_at > :as_of) OR " \
          "(pay_periods.committed_at IS NULL AND pay_periods.status <> 'committed')", as_of: as_of)
        .where("pay_periods.pay_date > ?", today)
        .order(:start_date, :id).first
      later&.pay_date || stepped_late_payday
    end
  end

  private

  def original_payroll
    return @original_payroll if defined?(@original_payroll)

    @original_payroll = later_regular_payrolls.order(:start_date, :id).first
  end

  def original_payroll_committed?
    payroll = original_payroll
    return false unless payroll&.pay_date

    if payroll.committed_at
      payroll.committed_at <= as_of
    else
      payroll.status == "committed"
    end
  end

  def later_regular_payrolls
    PayPeriod.where(company_id: pay_period.company_id, cycle: "regular", run_purpose: "regular",
      correction_status: nil, parallel_run: false)
      .where("test_workspace_role IS NULL OR test_workspace_role <> 'baseline'")
      .where.not(status: "retired_history")
      .where("start_date > ?", pay_period.end_date)
  end

  def period_days
    (pay_period.end_date - pay_period.start_date + 1).to_i
  end

  def stepped_payday(steps)
    (pay_period.pay_date || pay_period.end_date) + (period_days * steps).days
  end

  def stepped_late_payday
    floor = today + MINIMUM_LEAD_DAYS
    date = original_payday
    steps = date < floor ? ((floor - date).to_i + period_days - 1) / period_days : 0
    steps = [ steps, 1 ].max if original_payroll_committed?
    date + (period_days * steps).days
  end
end
