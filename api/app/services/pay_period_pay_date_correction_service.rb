# frozen_string_literal: true

# Corrects the pay date on an already-committed payroll run without changing
# payroll dollars. This is for clerical date mistakes discovered after checks
# or stubs have been issued.
class PayPeriodPayDateCorrectionService
  class Error < StandardError; end

  Result = Struct.new(
    :pay_period,
    :old_pay_date,
    :new_pay_date,
    :payroll_items_updated,
    :non_employee_checks_updated,
    :noop,
    keyword_init: true
  )

  def self.call(...)
    new(...).call
  end

  def initialize(pay_period:, new_pay_date:, reason:, actor: nil)
    @pay_period = pay_period
    @new_pay_date = parse_date(new_pay_date)
    @reason = reason.to_s.strip
    @actor = actor
  end

  def call
    raise Error, "A reason is required to correct a committed pay date" if reason.blank?

    result = nil

    ActiveRecord::Base.transaction do
      # The check write lock (organization, company, then this period), then
      # paychecks, as every payroll change and the employee stub posting take
      # them: the new date is printed on the run's checks.
      CheckWriteLock.lock!(company_id: pay_period.company_id, pay_period_ids: [ pay_period.id ])
      locked = PayPeriod.find(pay_period.id)
      old_pay_date = locked.pay_date

      validate!(locked, old_pay_date)

      if new_pay_date == old_pay_date
        result = Result.new(
          pay_period: locked,
          old_pay_date: old_pay_date,
          new_pay_date: new_pay_date,
          payroll_items_updated: 0,
          non_employee_checks_updated: 0,
          noop: true
        )
        next
      end

      PayrollLiabilityPaymentGuard.ensure_clear!(
        pay_period: locked,
        error_class: Error,
        action: "correcting its pay date"
      )

      loan_schedule_guard = LoanScheduleGuard.new(locked, old_pay_date, new_pay_date)
      loan_schedule_guard.validate_run!

      # A clerical correction isn't the payday rule; clear any recorded rule
      # shift so it can't vouch for the corrected date.
      locked.update!(pay_date: new_pay_date, pay_date_shift_reason: nil)
      loan_schedule_guard.validate_months!

      PayrollLiabilityPostingService.restate_for_pay_date!(
        pay_period: locked,
        actor: actor,
        reason: reason,
        old_pay_date: old_pay_date,
        new_pay_date: new_pay_date
      )

      payroll_items_updated = locked.payroll_items.where(check_date: old_pay_date).update_all(
        check_date: new_pay_date,
        updated_at: Time.current
      )
      non_employee_checks_updated = locked.non_employee_checks.active.without_catch_ups
        .where(paid_at: nil, payment_date: old_pay_date)
        .update_all(payment_date: new_pay_date, updated_at: Time.current)

      refresh_affected_ytd_snapshots!(locked, old_pay_date)

      result = Result.new(
        pay_period: locked,
        old_pay_date: old_pay_date,
        new_pay_date: new_pay_date,
        payroll_items_updated: payroll_items_updated,
        non_employee_checks_updated: non_employee_checks_updated,
        noop: false
      )
    end

    result
  end

  # docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §4.6. Applies when the company
  # has a scheduled loan or schedule entries. A run that recorded scheduled
  # loan deductions is voided and redone instead, and so is a move to another
  # month of a run with any scheduled-loan line: its frozen lines keep the old
  # month, which missed-month detection would then read against the new pay
  # date. Any other committed run may move only when no committed run's
  # scheduled loan payday changes in the old or the new month.
  class LoanScheduleGuard
    def initialize(run, old_pay_date, new_pay_date)
      @run = run
      @move = "#{old_pay_date.strftime('%b %-d')} to #{new_pay_date.strftime('%b %-d')}"
      @months = [ old_pay_date.beginning_of_month, new_pay_date.beginning_of_month ].uniq
      @applies = old_pay_date != new_pay_date && (
        EmployeeLoan.where(company_id: run.company_id, deduction_schedule: LoanSchedules::SECOND_PAYDAY_OF_MONTH).exists? ||
        EmployeeLoanScheduleEntry.where(company_id: run.company_id).exists?
      )
    end

    def validate_run!
      return unless @applies

      lines = PayrollItemLoanScheduleLine.where(pay_period_id: @run.id)
      recorded = EmployeeLoanScheduleEntry.where(pay_period_id: @run.id).exists? ||
        lines.where(slot_status: %w[scheduled collect_only]).exists? || lines.where("jsonb_array_length(missed) > 0").exists?
      raise Error, "This payroll recorded scheduled loan deductions. Void and redo it to change its pay date." if recorded
      if @months.size > 1 && lines.exists?
        raise Error, "This payroll has scheduled loan lines for #{@months.first.strftime('%B')}. " \
          "Void and redo it to move its pay date to #{@months.last.strftime('%B')}."
      end

      @before = statuses
    end

    def validate_months!
      return unless @applies
      return if statuses == @before

      old_month, new_month = @months.first, @months.last
      months = @months.size == 1 ? old_month.strftime("%B") : "#{old_month.strftime('%B')} and #{new_month.strftime('%B')}"
      raise Error, "Moving this payroll from #{@move} would change which payday is scheduled for loan deductions in #{months}."
    end

    private

    # The calendar answer for each committed run with scheduled-loan lines in
    # the affected months (and for this run).
    def statuses
      runs = PayPeriod.where(company_id: @run.company_id, status: "committed")
        .where(id: PayrollItemLoanScheduleLine.select(:pay_period_id))
        .select { |run| @months.include?(run.pay_date.beginning_of_month) }
      runs << @run unless runs.any? { |run| run.id == @run.id }
      runs.sort_by(&:id).to_h do |run|
        run = run.id == @run.id ? @run : run
        eligible = LoanSchedules::MonthPaydays.payday_run?(run) || LoanSchedules::MonthPaydays.stand_in_run?(run)
        [ run.id, eligible ? LoanSchedules::MonthPaydays.calendar(run).status : "not_scheduled" ]
      end
    end
  end

  private

  attr_reader :pay_period, :new_pay_date, :reason, :actor

  def parse_date(value)
    return value if value.is_a?(Date)
    raise Error, "pay_date is required" if value.blank?

    Date.iso8601(value.to_s)
  rescue Date::Error
    raise Error, "pay_date must be a valid YYYY-MM-DD date"
  end

  def validate!(locked, old_pay_date)
    raise Error, "Only committed pay periods can have a committed pay date correction" unless locked.committed?
    raise Error, "Cannot correct the pay date on a voided pay period" if locked.voided?
    raise Error, "Pay date must be on or after end date" if new_pay_date < locked.end_date

    if new_pay_date.year != old_pay_date.year
      raise Error, "Committed pay date corrections must stay in the same tax year"
    end
  end

  def refresh_affected_ytd_snapshots!(locked, old_pay_date)
    lower_bound = [ old_pay_date, locked.pay_date ].min

    affected_period_ids = PayPeriod.reportable_committed
                                   .where(company_id: locked.company_id)
                                   .where(pay_date: lower_bound..Date.new(locked.pay_date.year, 12, 31))
                                   .pluck(:id)

    PayrollYtdSnapshotRefresh.refresh!(PayrollItem.financially_reportable.where(pay_period_id: affected_period_ids))
  end
end
