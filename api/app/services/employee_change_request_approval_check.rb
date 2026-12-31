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
  # leaving or a return. Every message says nothing was changed. effective_on
  # is the Raise starts date staff typed, when they changed it.
  def self.error_message(error, request, effective_on: nil)
    employee = request.employee
    name = employee.full_name
    start = raise_date(request, effective_on)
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
      locked_raise_message(request, date: start)
    when EmployeeCompensationChangeService::PayrollTimingConfirmationRequired
      "Choose which open payroll should use this raise: put the date it starts in Raise starts and approve again."
    when EmployeeRaisePlan::JobConflict
      error.message
    when EmployeeCompensationChangeService::ConflictError
      conflict_message(request, start)
    when EmployeeCompensationChangeService::Error
      if error.message == "Unknown wage rate on this date"
        "#{employee.first_name}'s main rate didn't exist yet on #{day(start)}. Choose a later date in Raise starts, or refuse this request."
      else
        error.message
      end
    when EmployeeChangeRequest::NoLongerApplies
      error.message
    else
      error.message
    end
    "Nothing was changed. #{text}"
  end

  # The date the raise would start: what staff typed in Raise starts, or the
  # date the client asked for.
  def self.raise_date(request, effective_on = nil)
    typed = begin
      Date.iso8601(effective_on.to_s) if effective_on.present?
    rescue Date::Error
      nil
    end
    typed || request.proposed_compensation_effective_on || PayrollBusinessClock.today
  end

  # The compensation service refuses a raise while any pay change is
  # scheduled after today, or one already starts on or after the raise.
  def self.conflict_message(request, start)
    employee = request.employee
    today = PayrollBusinessClock.today
    # The same changes EmployeeCompensationChangeService#validate_scheduled_conflict!
    # counts for a client's raise: pay rate and pay basis, and the main rate only.
    main_rate_ids = Array(request.proposed_changes["wage_rates"]).filter_map { |rate| rate.is_a?(Hash) ? rate["id"] : nil }
    scopes = [ employee.employee_compensation_changes.where.not(source: %w[backfill employee_creation client_portal]),
               employee.employee_wage_rate_versions.where.not(source: %w[backfill wage_rate_created])
                 .where(employee_wage_rate_id: main_rate_ids) ]
    scheduled = scopes.filter_map { |scope| scope.where("effective_on > ?", today).minimum(:effective_on) }.min
    if scheduled
      "#{employee.full_name} already has a pay change scheduled for #{day(scheduled)}. " \
        "Review or cancel that one on their pay history first, then approve this request. A later Raise starts date won't help."
    else
      later = scopes.filter_map { |scope| scope.where("effective_on >= ?", start).maximum(:effective_on) }.max
      after = later ? " on #{day(later)}" : " on or after #{day(start)}"
      "#{employee.full_name} already has a pay change#{after}. " \
        "Choose a Raise starts date after it, or refuse this request."
    end
  end

  def self.locked_raise_message(request, date: raise_date(request))
    employee = request.employee
    period = EmployeeCompensationChangeService.locking_periods(employee).where("pay_periods.end_date >= ?", date)
      .order("pay_periods.start_date").first
    locked = EmployeeCompensationChangeService.locked_through(employee)
    return "Payroll is already approved or finished on #{day(date)}. Choose a later date in Raise starts." unless period && locked

    state = period.status == "committed" ? "finished" : "approved"
    "The #{payroll_name(period)} is #{state}, so this raise can't start #{day(date)}. That payroll keeps the old pay. " \
      "Approve it from #{day(locked + 1)} instead (change Raise starts), and pay any back pay for " \
      "#{date_range(date, locked)} as a separate line on the next payroll."
  end

  # effective_on: the Raise starts date staff typed, when it differs from the
  # one the client asked for. Leaving and return dates aren't changed by staff.
  def initialize(request, effective_on: nil)
    @request = request
    @employee = request.employee
    @effective_on = effective_on
  end

  def raise_plan
    return unless @request.raise_request? && @request.pending?

    @raise_plan ||= EmployeeRaisePlan.new(employee: @employee, effective_on: self.class.raise_date(@request, @effective_on),
      pay_rate: @request.proposed_changes["pay_rate"] || Array(@request.proposed_changes["wage_rates"]).first&.fetch("rate", nil))
  end

  # [{ code:, key:, message: }] for the staff review page. Empty when nothing
  # needs attention or the request isn't one of the three. key says which
  # warning it is (its kind, payroll and date), so an approval can name the
  # ones staff saw without depending on the wording.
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

  # about: what the warning is about, such as a payroll or a date.
  def warning(code, message, *about)
    { code: code, key: [ code, *about.map { |part| part.is_a?(PayPeriod) ? "payroll-#{part.id}" : part } ].join(":"), message: message }
  end

  def termination_warnings
    groups = EmployeeStatusTransitionService.open_run_groups(@employee, effective_date: date)
    list = groups.fetch(:remove).select(&:approved?).map do |run|
      warning("approved_after_last_day", "The #{self.class.payroll_name(run)} is approved and starts after #{name}'s last day. " \
        "Unapprove it before you approve this, or approving will be refused.", run, date)
    end
    list += groups.fetch(:check).select(&:approved?).map do |run|
      warning("approved_covers_part", "The #{self.class.payroll_name(run)} is approved and covers #{name}'s last day. " \
        "After you approve, unapprove it, calculate it again and send it for approval again.", run, date)
    end
    list += groups.fetch(:remove).select { |run| run.status == "calculated" }.map do |run|
      warning("calculated_needs_recalc", "The #{self.class.payroll_name(run)} is calculated with #{name} on it. " \
        "After you approve, take them off it and calculate it again.", run, "remove", date)
    end
    list += groups.fetch(:check).select { |run| run.status == "calculated" }.map do |run|
      warning("calculated_needs_recalc", "The #{self.class.payroll_name(run)} is calculated. " \
        "After you approve, check #{name}'s hours stop on #{self.class.day(date)} and calculate it again.", run, "check", date)
    end
    # Drafts that already hold a paycheck for them, as the staff Terminate
    # dialog lists: no paycheck is taken off automatically.
    list += groups.fetch(:remove).select { |run| run.status == "draft" }.map do |run|
      warning("draft_after_last_day", "The #{self.class.payroll_name(run)} is a draft with a paycheck for #{name}, " \
        "and it starts after their last day. After you approve, take them off it.", run, date)
    end
    list += groups.fetch(:check).select { |run| run.status == "draft" }.map do |run|
      warning("draft_covers_last_day", "The #{self.class.payroll_name(run)} is a draft with a paycheck for #{name}, " \
        "and it covers their last day. They stay on it for days before #{self.class.day(date)}; " \
        "check their hours stop that day.", run, date)
    end
    list + on_payroll(payroll_runs.where(status: FINISHED_STATUSES).where("end_date > ?", date)).order(:start_date).map do |run|
      warning("finished_after_last_day", "The #{self.class.payroll_name(run)} is finished and paid #{name} for days after " \
        "#{self.class.day(date)}. Approving doesn't change it; check whether they were overpaid.", run, date)
    end
  end

  # Every payroll from the return date on, not only the one that contains
  # it, and the IRS lock-in letter the staff Reactivate dialog shows.
  def rehire_warnings
    runs = payroll_runs.where(status: %w[calculated approved committed]).where("end_date >= ?", date).order(:start_date)
    list = runs.map do |run|
      where = run.start_date <= date ? "covers #{name}'s return on #{self.class.day(date)}" : "is after #{name}'s return on #{self.class.day(date)}"
      if run.status == "calculated"
        warning("calculated_needs_recalc", "The #{self.class.payroll_name(run)} is calculated and #{where}. " \
          "After you approve, add them to it and calculate it again.", run, date)
      else
        state = run.status == "committed" ? "finished" : "approved"
        warning("#{state}_covers_part", "The #{self.class.payroll_name(run)} is #{state} and #{where}. " \
          "Approving doesn't add them to it: pay those days on the next payroll" \
          "#{state == 'approved' ? ', or unapprove it and add them' : ''}.", run, date)
      end
    end
    list << irs_lock_in_warning if irs_lock_in?
    list
  end

  def irs_lock_in?
    return false if @employee.contractor? || !ModuleSwitch.on?(@employee.company, W4LockInGuard::KEY)

    W4WithholdingLetterTimeline.new(@employee).active_on(date, prospective_rehire: true).present?
  end

  def irs_lock_in_warning
    warning("irs_lock_in", "The IRS set #{name}'s withholding with a lock-in letter. " \
      "That still applies when they come back on #{self.class.day(date)}.", date)
  end

  def raise_warnings
    start = raise_plan.effective_on
    list = []
    locked = raise_plan.locking_periods
    if locked.exists?
      list << warning("finished_covers_part", self.class.locked_raise_message(@request, date: start),
        *locked.order("pay_periods.start_date").map { |period| "#{period.id}-#{period.status}" }, start)
    end
    open_periods = PayrollCompensationImpact.open_periods(@employee).select { |period| period.end_date >= start }
    open_periods.select { |period| period.status == "calculated" }.each do |period|
      list << warning("calculated_needs_recalc", "The #{self.class.payroll_name(period)} is calculated. " \
        "Approving this raise means it needs calculating again.", period, start)
    end
    shared = PayrollReviewPackage.current.where(pay_period_id: open_periods.map(&:id), status: "pending")
      .where.not(published_at: nil).includes(:pay_period).to_a.uniq(&:pay_period_id)
    shared.each do |package|
      list << warning("client_draft_replaced", "#{@employee.company.name} is looking at the draft for the " \
        "#{self.class.payroll_name(package.pay_period)}. Approving this raise replaces that draft: calculate again and send them the new one.", package.pay_period, start)
    end
    if (period = open_periods.find { |row| row.start_date < start })
      list << warning("mid_period", mid_period_message(period, start), period, period.end_date, start)
    end
    list
  end

  # Pay resolves on the payroll's last day, so a raise starting partway
  # through pays the whole payroll at the new amount. What to do about it
  # depends on how the person is paid.
  def mid_period_message(period, start)
    payroll = self.class.payroll_name(period)
    last = self.class.day(period.end_date)
    next_day = self.class.day(period.end_date + 1)
    lead = "The raise starts partway through the #{payroll}, on #{self.class.day(start)}."
    if @employee.payroll_compensation_on(start).hourly_pay_basis?
      "#{lead} That payroll pays every hour at the new rate, the rate on #{last}. " \
        "If hours before #{self.class.day(start)} should get the old rate, split those hours on that payroll, " \
        "or change Raise starts to #{next_day}."
    else
      "#{lead} That payroll pays the whole period at the new pay, the pay on #{last}, not part old and part new. " \
        "If the days before #{self.class.day(start)} should get the old pay, change Raise starts to #{next_day} " \
        "and add the raise for #{self.class.date_range(start, period.end_date)} as a separate line on that payroll."
    end
  end
end
