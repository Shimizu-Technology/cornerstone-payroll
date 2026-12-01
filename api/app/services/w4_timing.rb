# frozen_string_literal: true

# When a received Form W-4 must and may take effect. Payroll picks the
# governing election by pay date (Employee#w4_election_on), so every date here
# is a pay date: a period's start or end date never becomes an election's
# effective_on. Digital W-4 plan, sections 4.2 to 4.5.
#
# A first W-4 is due on receipt; a replacement no later than 30 days after
# receipt (IRC 3402(f)(3)). A form never governs a payroll paid before the
# employer received it. Runs of every purpose count, except system correction
# paychecks, which recompute an earlier paycheck under the election that
# governed it. Schedules Payroll can't predict fall back to saved runs only.
class W4Timing
  class TimingError < ArgumentError; end

  REPLACEMENT_DAYS = 30
  ATTENTION_BUSINESS_DAYS = 5
  CLOSED_STATUSES = %w[approved committed].freeze
  PREDICTION_LOOKBACK = 62
  PREDICTION_LIMIT = 80

  # pay_period is nil for a run predicted from the pay schedule.
  Run = Data.define(:pay_date, :start_date, :end_date, :status, :run_purpose, :pay_period) do
    def predicted? = pay_period.nil?
    def closed? = status.in?(CLOSED_STATUSES)
    def open_draft? = predicted? || status == "draft"
  end

  # Every run paid on the same date uses the same election, so a reviewer
  # targets a pay date. pay_date is nil for "the next payroll you create".
  Target = Data.define(:pay_date, :runs, :effective_on) do
    def recalculation_needed? = runs.any? { |run| run.status == "calculated" }
    def all_open_drafts? = runs.all?(&:open_draft?)
  end

  # due_on for the IRS 30-day rule. An exempt renewal received by the old
  # exemption's deadline is due the day after the deadline at the latest; a
  # next-year edition can't take effect before January 1 (reg 31.3402(f)(3)-1).
  def self.due_on(received_on:, first_w4:, form_year: nil, exempt_deadline: nil)
    received = received_on.to_date
    due = first_w4 ? received : received + REPLACEMENT_DAYS
    due = [ due, exempt_deadline.to_date + 1 ].min if exempt_deadline && !first_w4 && received <= exempt_deadline.to_date
    due = [ due, Date.new(form_year.to_i, 1, 1) ].max if form_year && form_year.to_i > received.year
    due
  end

  attr_reader :employee, :received_on, :signed_on, :form_year, :due_on, :today

  # first_w4 defaults to "no election other than default withholding yet".
  def initialize(employee:, received_on:, signed_on: nil, form_year: nil, first_w4: nil, exempt_deadline: nil, today: PayrollBusinessClock.today)
    @employee = employee
    @received_on = received_on.to_date
    @signed_on = (signed_on || received_on).to_date
    raise TimingError, "The date received can't be before the date the W-4 was signed" if @received_on < @signed_on

    @form_year = form_year&.to_i
    @first_w4 = first_w4.nil? ? employee.employee_w4_elections.where.not(source: "default_withholding").none? : first_w4
    @today = today.to_date
    @due_on = self.class.due_on(received_on: @received_on, first_w4: @first_w4, form_year: @form_year, exempt_deadline: exempt_deadline)
  end

  def first_w4? = @first_w4

  # Signed in December on next year's final edition.
  def next_year_edition? = form_year.present? && form_year > received_on.year

  # Saved runs plus pay dates predicted from the schedule, oldest first.
  def runs
    @runs ||= (saved_runs + predicted_runs).sort_by { |run| [ run.pay_date, run.predicted? ? 1 : 0, run.pay_period&.id.to_i ] }
  end

  def predictable?
    return @predictable if defined?(@predictable)

    entry = catalog.next_scheduled_entry(on_or_after: received_on)
    @predictable = entry.present? && entry.pay_date.present?
  end

  def latest_closed_pay_date
    runs.select(&:closed?).map(&:pay_date).max
  end

  def pay_dates
    runs.group_by(&:pay_date).map { |pay_date, same_day| Target.new(pay_date: pay_date, runs: same_day, effective_on: effective_on_for(pay_date)) }
  end

  # The first run, saved or predicted, paid on or after due_on. nil means
  # "the first payroll paid on or after due_on" until such a run exists.
  def apply_by
    pay_dates.find { |target| target.pay_date >= due_on }
  end

  # Closed runs paid on or after due_on: unapprove and recalculate them, or
  # the W-4 applies late.
  def closed_runs_on_or_after_due
    runs.select { |run| run.closed? && run.pay_date >= due_on }
  end

  # The election's effective_on when the reviewer targets pay_date.
  def effective_on_for(pay_date)
    closed_floor = latest_closed_pay_date&.next_day
    if next_year_edition?
      [ Date.new(form_year, 1, 1), received_on, closed_floor ].compact.max
    elsif first_w4?
      [ employee.hire_date, signed_on, received_on, closed_floor ].compact.max
    else
      previous = pay_date && runs.map(&:pay_date).select { |date| date < pay_date }.max
      [ signed_on, received_on, previous&.next_day ].compact.max
    end
  end

  # Pay dates the reviewer may choose. A first W-4 and a next-year edition
  # have one fixed effective date; a replacement may target any pay date from
  # the first one after every closed pay date to the apply-by payroll, unless
  # its effective_on would pass the hard stop.
  def targets
    @targets ||= if first_w4? || next_year_edition?
      fixed = effective_on_for(nil)
      first = pay_dates.find { |target| target.pay_date >= fixed }
      [ first ? first.with(effective_on: fixed) : next_created_target(fixed) ]
    else
      closed = latest_closed_pay_date
      limit = apply_by&.pay_date
      pay_dates.select do |target|
        target.pay_date >= received_on && (closed.nil? || target.pay_date > closed) &&
          (limit.nil? || target.pay_date <= limit) && target.effective_on <= due_on
      end.then do |choices|
        next choices if predictable? || choices.any?(&:all_open_drafts?)

        fallback = next_created_target(replacement_fallback_effective_on)
        fallback.effective_on <= due_on ? choices + [ fallback ] : choices
      end
    end
  end

  # The next payroll that isn't calculated yet (Leon's decision 1). For a
  # schedule Payroll can't predict with no such run saved, the next payroll
  # staff create; otherwise the earliest allowed pay date.
  def default_target
    targets.find(&:all_open_drafts?) || targets.first
  end

  def validate_effective_on!(date)
    date = date.to_date
    raise TimingError, "A W-4 can't take effect before the employer received it" if date < [ signed_on, received_on ].max
    if (closed = latest_closed_pay_date) && date <= closed
      raise TimingError, "That date would change a payroll that's already approved or committed"
    end
    raise TimingError, "A W-4 can't take effect before January 1 of its form year" if next_year_edition? && date < Date.new(form_year, 1, 1)
    raise TimingError, "By law this W-4 applies no later than payrolls paid on #{due_on.iso8601}" if !first_w4? && date > due_on

    date
  end

  # Queue attention starts 5 business days before due_on while no saved run
  # is paid on or after it (section 4.5).
  def attention_on
    date = due_on
    ATTENTION_BUSINESS_DAYS.times do
      date -= 1
      date -= 1 until business_day?(date)
    end
    date
  end

  def attention_needed?
    runs.none? { |run| !run.predicted? && run.pay_date >= due_on } && today >= attention_on
  end

  private

  def company
    employee.company
  end

  def catalog
    @catalog ||= PayrollSubmissions::Catalog.new(company: company, today: today)
  end

  # A pay date before receipt can't be governed, so it doesn't matter here.
  def saved_runs
    @saved_runs ||= saved_scope.where("pay_date >= ?", received_on).order(:pay_date, :id).to_a
      .reject { |period| PayrollReadinessPolicy.system_generated_correction_run?(period) }.map do |period|
        Run.new(pay_date: period.pay_date, start_date: period.start_date, end_date: period.end_date,
          status: period.status, run_purpose: period.run_purpose, pay_period: period)
      end
  end

  def saved_scope
    scope = company.pay_periods.reportable_periods.without_training_baselines
    company.practice_copy? ? scope : scope.where(parallel_run: false)
  end

  def predicted_runs
    return [] unless predictable?

    reference = received_on - PREDICTION_LOOKBACK
    # A saved regular run replaces its predicted period, even when its pay date moved.
    saved_periods = saved_scope.where(run_purpose: "regular").where("end_date >= ?", reference).pluck(:start_date, :end_date)
    horizon = [ due_on, today ].max + PREDICTION_LOOKBACK
    reference = received_on unless catalog.next_scheduled_entry(on_or_after: reference)
    predicted = []
    PREDICTION_LIMIT.times do
      entry = catalog.next_scheduled_entry(on_or_after: reference)
      break unless entry&.pay_date

      if entry.pay_date >= received_on && !saved_periods.include?([ entry.start_date, entry.end_date ])
        predicted << Run.new(pay_date: entry.pay_date, start_date: entry.start_date, end_date: entry.end_date,
          status: "predicted", run_purpose: "regular", pay_period: nil)
      end
      break if entry.pay_date > horizon

      reference = entry.end_date.next_day
    end
    predicted
  end

  # Section 4.5: with no saved run left to target, "the next payroll you
  # create", effective the day after the latest saved pay date.
  def replacement_fallback_effective_on
    latest_saved = runs.reject(&:predicted?).map(&:pay_date).max
    [ signed_on, received_on, latest_saved&.next_day ].compact.max
  end

  def next_created_target(effective_on)
    Target.new(pay_date: nil, runs: [], effective_on: effective_on)
  end

  def business_day?(date)
    return false if date.saturday? || date.sunday?
    return true unless BusinessCalendar.supported_years.include?(date.year)

    BusinessCalendar.business_day?(date, jurisdiction: :guam)
  end
end
