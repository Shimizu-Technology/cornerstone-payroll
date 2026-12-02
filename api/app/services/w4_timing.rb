# frozen_string_literal: true

# When a received Form W-4 must and may take effect. Payroll picks the
# governing election by pay date (Employee#w4_election_on), so every date here
# is a pay date: a period's start or end date never becomes an election's
# effective_on. Digital W-4 plan, sections 4.2 to 4.5.
#
# A first W-4 is due on receipt; a replacement no later than 30 days after
# receipt (IRC 3402(f)(3)). A form never governs a payroll paid before the
# employer received it. Runs of every purpose count, including a void-and-redo
# that withholds under the live election; only corrective paychecks that
# replay the original's frozen W-4 are left out. Schedules Payroll can't
# predict fall back to saved runs only.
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

  # No effective date is lawful and open: approved or committed runs sit on
  # or after due_on. "Unapprove and recalculate <payroll>, or this W-4 will be
  # late" (section 4.3).
  Conflict = Data.define(:due_on, :closed_runs)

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

  attr_reader :employee, :received_on, :signed_on, :form_year, :due_on, :today, :min_effective_on, :max_effective_on

  # first_w4 defaults to "no election other than default withholding yet".
  def initialize(
    employee:,
    received_on:,
    signed_on: nil,
    form_year: nil,
    first_w4: nil,
    exempt_deadline: nil,
    min_effective_on: nil,
    max_effective_on: nil,
    today: PayrollBusinessClock.today
  )
    @employee = employee
    @received_on = received_on.to_date
    @signed_on = (signed_on || received_on).to_date
    raise TimingError, "The date received can't be before the date the W-4 was signed" if @received_on < @signed_on

    @form_year = form_year&.to_i
    @first_w4 = first_w4.nil? ? employee.employee_w4_elections.where.not(source: "default_withholding").none? : first_w4
    @min_effective_on = min_effective_on&.to_date
    @max_effective_on = max_effective_on&.to_date
    @today = today.to_date
    @due_on = self.class.due_on(received_on: @received_on, first_w4: @first_w4, form_year: @form_year, exempt_deadline: exempt_deadline)
  end

  def first_w4? = @first_w4

  # Signed (in December) on next year's final edition. It takes effect on
  # January 1 at the earliest, whenever it was received.
  def next_year_edition? = form_year.present? && form_year > signed_on.year

  # A first W-4 and a next-year edition have one lawful effective date.
  def fixed_effective_on?
    first_w4? || next_year_edition?
  end

  # Saved runs plus pay dates predicted from the schedule, oldest first.
  def runs
    @runs ||= (saved_runs + predicted_runs).sort_by { |run| [ run.pay_date, run.predicted? ? 1 : 0, run.pay_period&.id.to_i ] }
  end

  # Whether the pay schedule, in any version in effect through due_on, can be
  # predicted at least that far (section 4.5).
  def predictable?
    predicted_runs
    @predicted_through.present? && @predicted_through >= due_on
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
    return fixed_effective_on if fixed_effective_on?

    previous = pay_date && runs.map(&:pay_date).select { |date| date < pay_date }.max
    [ signed_on, received_on, min_effective_on, previous&.next_day ].compact.max
  end

  # The one effective date of a first W-4 or a next-year edition.
  # Both floors apply to a new hire's first W-4 on next year's edition.
  def fixed_effective_on
    floors = [ signed_on, received_on, min_effective_on, latest_closed_pay_date&.next_day ]
    floors << employee.hire_date if first_w4?
    floors << Date.new(form_year, 1, 1) if next_year_edition?
    floors.compact.max
  end

  # Pay dates the reviewer may choose, each with its effective date. Every
  # choice passes effective_on_error, so the service never offers a date it
  # would refuse. A replacement may target any pay date from the first one
  # after every closed pay date to the apply-by payroll.
  def targets
    @targets ||= begin
      valid = candidate_targets.select { |target| effective_on_error(target.effective_on).nil? }
      # Only approved or committed runs on or after due_on make a conflict;
      # otherwise the next payroll staff create is still a lawful choice.
      if valid.empty? && !fixed_effective_on? && closed_runs_on_or_after_due.empty?
        fallback = next_created_target(replacement_fallback_effective_on)
        valid = [ fallback ] if effective_on_error(fallback.effective_on).nil?
      end
      valid
    end
  end

  # The next payroll that isn't calculated yet (Leon's decision 1). For a
  # schedule Payroll can't predict with no such run saved, the next payroll
  # staff create; otherwise the earliest allowed pay date. nil with a conflict.
  def default_target
    targets.find(&:all_open_drafts?) || targets.first
  end

  # Always names the runs that cause it.
  def conflict
    Conflict.new(due_on: due_on, closed_runs: closed_runs_on_or_after_due) if targets.empty? && closed_runs_on_or_after_due.any?
  end

  def validate_effective_on!(date)
    date = date.to_date
    error = effective_on_error(date)
    raise TimingError, error if error

    date
  end

  # Why date can't be this W-4's effective_on, or nil when it can.
  def effective_on_error(date)
    if date < [ signed_on, received_on ].max
      "A W-4 can't take effect before the employer received it"
    elsif min_effective_on && date < min_effective_on
      "This correction can't take effect before the original election governed on #{min_effective_on.iso8601}"
    elsif max_effective_on && date > max_effective_on
      "This correction can't take effect on or after the replacement W-4 starting #{max_effective_on.next_day.iso8601}"
    elsif next_year_edition? && date < Date.new(form_year, 1, 1)
      "A W-4 can't take effect before January 1 of its form year"
    elsif (closed = latest_closed_pay_date) && date <= closed
      "That date would change a payroll that's already approved or committed"
    elsif fixed_effective_on? && date != fixed_effective_on
      "This W-4 takes effect on #{fixed_effective_on.iso8601}"
    elsif !first_w4? && date > due_on
      "By law this W-4 applies no later than payrolls paid on #{due_on.iso8601}"
    end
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

  def next_run_due?
    next_run = runs.find { |run| !run.closed? && run.pay_date >= today }
    next_run.present? && next_run.pay_date >= due_on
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
      .reject { |period| historical_replay_run?(period) }.map do |period|
        Run.new(pay_date: period.pay_date, start_date: period.start_date, end_date: period.end_date,
          status: period.status, run_purpose: period.run_purpose, pay_period: period)
      end
  end

  # A system correction run whose every paycheck replays the original's
  # frozen W-4 (the approval check's definition). A void-and-redo withholds
  # under the live election, so it counts like any other run.
  def historical_replay_run?(period)
    return false unless PayrollReadinessPolicy.system_generated_correction_run?(period)

    items = period.payroll_items.financially_reportable.includes(:employee, :correction_for_payroll_item).to_a
    items.any? && items.all? { |item| EmployeeDocumentReadiness.replays_original_w4?(item, period) }
  end

  def saved_scope
    scope = company.pay_periods.reportable_periods.without_training_baselines
    company.practice_copy? ? scope : scope.where(parallel_run: false)
  end

  def candidate_targets
    if fixed_effective_on?
      first = pay_dates.find do |target|
        target.pay_date >= fixed_effective_on && (max_effective_on.nil? || target.pay_date <= max_effective_on)
      end
      return [ first ? first.with(effective_on: fixed_effective_on) : next_created_target(fixed_effective_on) ]
    end

    closed = latest_closed_pay_date
    limit = [ apply_by&.pay_date, max_effective_on ].compact.min
    choices = pay_dates.select do |target|
      (closed.nil? || target.pay_date > closed) &&
        (min_effective_on.nil? || target.pay_date >= min_effective_on) &&
        (limit.nil? || target.pay_date <= limit)
    end
    return choices if predictable? || choices.any?(&:all_open_drafts?)

    choices + [ next_created_target(replacement_fallback_effective_on) ]
  end

  # Follows every schedule version from before receipt through the horizon.
  # A span under a version Payroll can't predict (a manual or unanchored
  # schedule) may hold a payroll of its own, so coverage stops where such a
  # gap starts: a prediction paid on or after it might not be the next
  # payroll. A span with no schedule at all expects no payroll. A gap that
  # ended more than the longest regular pay-date offset before receipt can't
  # pay anything this form governs.
  def predicted_runs
    @predicted_runs ||= begin
      reference = received_on - PREDICTION_LOOKBACK
      # A saved regular run replaces its predicted period, even when its pay date moved.
      saved_periods = saved_scope.where(run_purpose: "regular").where("end_date >= ?", reference).order(:pay_date)
        .pluck(:start_date, :end_date, :pay_date).to_h { |start_date, end_date, pay_date| [ [ start_date, end_date ], pay_date ] }
      horizon = [ due_on, today ].max + PREDICTION_LOOKBACK
      predicted = []
      covered_dates = []
      gap_from = nil
      PREDICTION_LIMIT.times do
        break if reference > horizon

        entry = catalog.next_scheduled_entry(on_or_after: reference)
        unless entry&.pay_date
          gap_start = reference
          schedule = CompanyPaySchedule.for_date(company.id, gap_start)
          unpredictable = schedule.present? && (entry.present? || !predictable_schedule?(schedule))
          reference = company.company_pay_schedules.where("effective_on > ?", reference).minimum(:effective_on)
          if unpredictable && (reference || horizon) + CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS >= received_on
            gap_from = [ gap_start, received_on ].max
            break
          end
          break unless reference

          next
        end

        # A saved run replaces its predicted period, so coverage uses the
        # saved pay date, not the discarded prediction.
        saved_pay_date = saved_periods[[ entry.start_date, entry.end_date ]]
        covered_dates << (saved_pay_date || entry.pay_date)
        if saved_pay_date.nil? && entry.pay_date >= received_on
          predicted << Run.new(pay_date: entry.pay_date, start_date: entry.start_date, end_date: entry.end_date,
            status: "predicted", run_purpose: "regular", pay_period: nil)
        end
        break if entry.pay_date > horizon

        reference = entry.end_date.next_day
      end
      before_gap = ->(date) { gap_from.nil? || date < gap_from }
      @predicted_through = covered_dates.select { |date| date >= received_on && before_gap.call(date) }.max
      predicted.select { |run| before_gap.call(run.pay_date) }
    end
  end

  # Section 4.5: with no saved run left to target, "the next payroll you
  # create", effective the day after the latest saved pay date.
  def replacement_fallback_effective_on
    latest_saved = runs.reject(&:predicted?).map(&:pay_date)
      .select { |date| max_effective_on.nil? || date <= max_effective_on }.max
    [ signed_on, received_on, min_effective_on, latest_saved&.next_day ].compact.max
  end

  def next_created_target(effective_on)
    Target.new(pay_date: nil, runs: [], effective_on: effective_on)
  end

  def predictable_schedule?(schedule)
    catalog.derivable?(schedule) && !schedule.manual_dates?
  end

  def business_day?(date)
    return false if date.saturday? || date.sunday?
    return true unless BusinessCalendar.supported_years.include?(date.year)

    BusinessCalendar.business_day?(date, jurisdiction: :guam)
  end
end
