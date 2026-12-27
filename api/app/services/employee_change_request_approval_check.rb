# frozen_string_literal: true

# What staff need to know before approving a client's raise, leaving or
# return (piece 2b), and every refusal from the services that apply them,
# in plain words with the payroll's name and what to do.
#
# Read-only. Approval itself happens in EmployeeChangeRequest#apply!, inside
# one transaction, so a refusal leaves nothing half applied.
class EmployeeChangeRequestApprovalCheck
  FINISHED_STATUSES = %w[committed].freeze

  def self.payroll_name(period)
    "#{date_range(period.start_date, period.end_date)} payroll"
  end

  def self.date_range(first, last)
    if first.year != last.year
      "#{first.strftime('%b %-d, %Y')} – #{last.strftime('%b %-d, %Y')}"
    elsif first.month != last.month
      "#{first.strftime('%b %-d')} – #{last.strftime('%b %-d, %Y')}"
    else
      "#{first.strftime('%b %-d')}–#{last.strftime('%-d, %Y')}"
    end
  end

  def self.day(date)
    date.strftime("%b %-d, %Y")
  end

  # The staff-facing message for any error apply! raises for a raise, a
  # leaving or a return. Every message says nothing was changed.
  def self.error_message(error, request)
    employee = request.employee
    name = employee.full_name
    text = case error
    when EmployeeChangeRequest::NotYet
      "#{name}'s #{request.termination? ? 'last day' : 'return date'} is #{day(error.finish_on)}. " \
        "#{error.message} It stays in your Inbox until then."
    when EmployeeStatusTransitionService::ApprovedRunBlocked
      "The #{payroll_name(error.pay_period)} is approved and #{name} is on it. " \
        "Unapprove that payroll first, then approve this request."
    when EmployeeStatusTransitionService::Forbidden
      "You can't approve this one: #{error.message.sub(/\.\z/, '')}. Ask a manager or admin."
    when EmployeeStatusTransitionService::Error
      "#{error.message.sub(/\.\z/, '')}. Refuse this request with a note, or ask the client for a different date."
    when EmployeeCompensationChangeService::LockedPeriodError
      locked_raise_message(request)
    when EmployeeCompensationChangeService::PayrollTimingConfirmationRequired
      "Choose which open payroll should use this raise: put the date it starts in Start date and approve again."
    when EmployeeCompensationChangeService::ConflictError
      "#{name} already has another pay change on or after #{day(raise_date(request))}. " \
        "Look at their pay history, then approve with a later start date or refuse this request."
    when EmployeeChangeRequest::LifecycleChanged
      error.message
    else
      error.message
    end
    "Nothing was changed. #{text}"
  end

  def self.raise_date(request)
    request.proposed_compensation_effective_on || PayrollBusinessClock.today
  end

  def self.locked_raise_message(request, date: raise_date(request))
    employee = request.employee
    period = EmployeeCompensationChangeService.locking_periods(employee).where("pay_periods.end_date >= ?", date)
      .order("pay_periods.start_date").first
    locked = EmployeeCompensationChangeService.locked_through(employee)
    return "Payroll is already approved or finished on #{day(date)}. Choose a later start date." unless period && locked

    state = period.status == "committed" ? "finished" : "approved"
    "The #{payroll_name(period)} is #{state}, so this raise can't start #{day(date)}. That payroll keeps the old pay. " \
      "Approve it from #{day(locked + 1)} instead (change Start date), and pay any back pay for " \
      "#{date_range(date, locked)} as a separate line on the next payroll."
  end

  def initialize(request)
    @request = request
    @employee = request.employee
  end

  # [{ code:, message: }] for the staff review page. Empty when nothing needs
  # attention or the request isn't one of the three.
  def warnings
    return [] unless @request.pending?

    if @request.termination?
      termination_warnings
    elsif @request.rehire?
      rehire_warnings
    elsif @request.raise_request?
      raise_warnings
    else
      []
    end
  end

  private

  def name = @employee.full_name

  def date = @request.requested_effective_on

  def payroll_runs
    PayPeriod.where(company_id: @employee.company_id, run_purpose: EmployeeCompensationChangeService::LOCKING_RUN_PURPOSES,
      parallel_run: false, correction_status: nil)
  end

  def on_payroll(scope)
    scope.where(id: PayrollItem.where(employee_id: @employee.id).select(:pay_period_id))
  end

  def warning(code, message)
    { code: code, message: message }
  end

  def termination_warnings
    groups = EmployeeStatusTransitionService.open_run_groups(@employee, effective_date: date)
    list = groups.fetch(:remove).select(&:approved?).map do |run|
      warning("approved_after_last_day", "The #{self.class.payroll_name(run)} is approved and starts after #{name}'s last day. " \
        "Unapprove it before you approve this, or approving will be refused.")
    end
    list += groups.fetch(:check).select(&:approved?).map do |run|
      warning("approved_covers_part", "The #{self.class.payroll_name(run)} is approved and covers #{name}'s last day. " \
        "After you approve, unapprove it, calculate it again and send it for approval again.")
    end
    list += groups.fetch(:remove).select { |run| run.status == "calculated" }.map do |run|
      warning("calculated_needs_recalc", "The #{self.class.payroll_name(run)} is calculated with #{name} on it. " \
        "After you approve, take them off it and calculate it again.")
    end
    list += groups.fetch(:check).select { |run| run.status == "calculated" }.map do |run|
      warning("calculated_needs_recalc", "The #{self.class.payroll_name(run)} is calculated. " \
        "After you approve, check #{name}'s hours stop on #{self.class.day(date)} and calculate it again.")
    end
    list + on_payroll(payroll_runs.where(status: FINISHED_STATUSES).where("end_date > ?", date)).order(:start_date).map do |run|
      warning("finished_after_last_day", "The #{self.class.payroll_name(run)} is finished and paid #{name} for days after " \
        "#{self.class.day(date)}. Approving doesn't change it; check whether they were overpaid.")
    end
  end

  def rehire_warnings
    covering = payroll_runs.where(status: %w[calculated approved committed]).where("start_date <= :d AND end_date >= :d", d: date)
      .order(:start_date)
    covering.map do |run|
      if run.status == "calculated"
        warning("calculated_needs_recalc", "The #{self.class.payroll_name(run)} is calculated and covers #{name}'s return. " \
          "After you approve, add them to it and calculate it again.")
      else
        state = run.status == "committed" ? "finished" : "approved"
        warning("#{state}_covers_part", "The #{self.class.payroll_name(run)} is #{state} and covers #{name}'s return on " \
          "#{self.class.day(date)}. Approving doesn't add them to it: pay those days on the next payroll" \
          "#{state == 'approved' ? ', or unapprove it and add them' : ''}.")
      end
    end
  end

  def raise_warnings
    start = self.class.raise_date(@request)
    list = []
    locked = EmployeeCompensationChangeService.locking_periods(@employee).where("pay_periods.end_date >= ?", start)
    if locked.exists?
      list << warning("finished_covers_part", self.class.locked_raise_message(@request, date: start))
    end
    open_periods = PayrollCompensationImpact.open_periods(@employee).select { |period| period.end_date >= start }
    open_periods.select { |period| period.status == "calculated" }.each do |period|
      list << warning("calculated_needs_recalc", "The #{self.class.payroll_name(period)} is calculated. " \
        "Approving this raise means it needs calculating again.")
    end
    shared = PayrollReviewPackage.current.where(pay_period_id: open_periods.map(&:id), status: "pending")
      .where.not(published_at: nil).includes(:pay_period).to_a.uniq(&:pay_period_id)
    shared.each do |package|
      list << warning("client_draft_replaced", "#{@employee.company.name} is looking at the draft for the " \
        "#{self.class.payroll_name(package.pay_period)}. Approving this raise replaces that draft: calculate again and send them the new one.")
    end
    if open_periods.any? { |period| period.start_date < start }
      period = open_periods.find { |row| row.start_date < start }
      list << warning("mid_period", "The raise starts partway through the #{self.class.payroll_name(period)}. " \
        "That payroll pays every hour at the rate in effect on #{self.class.day(period.end_date)}; split the hours if part should use the old rate.")
    end
    list
  end
end
