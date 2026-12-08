# frozen_string_literal: true

# Repayment intent is keyed by ledger identity, separate from a standalone
# deduction. An explicit zero skips this loan on this paycheck only.
class NamedPayrollLoanInput
  def self.apply!(payroll_item:, inputs:)
    values = inputs.respond_to?(:to_unsafe_h) ? inputs.to_unsafe_h : inputs
    raise ArgumentError, "Named loan inputs must be an object" unless values.is_a?(Hash)
    saved = payroll_item.named_loan_payments.to_h.deep_dup
    values.each do |id, raw|
      raise ArgumentError, "Loan ID is invalid" unless id.to_s.match?(/\A[1-9]\d*\z/)
      loan_id = Integer(id.to_s, 10)
      loan = payroll_item.employee.employee_loans.find_by(id: loan_id, company_id: payroll_item.company_id)
      raise ArgumentError, "Loan does not belong to this employee and client" unless loan
      data = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      raise ArgumentError, "Named loan input must include a mode and amount" unless data.is_a?(Hash)
      case data["mode"] || data[:mode]
      when "default"
        saved.delete(loan_id.to_s)
      when "override"
        amount = BigDecimal((data["amount"] || data[:amount]).to_s)
        raise ArgumentError, "#{loan.name}: repayment must be zero or a positive finite amount" unless amount.finite? && amount >= 0
        saved[loan_id.to_s] = amount.round(2).to_s("F")
      else
        raise ArgumentError, "Named loan input mode must be default or override"
      end
    end
    payroll_item.named_loan_payments = saved
    validate!(payroll_item)
  rescue TypeError, FloatDomainError
    raise ArgumentError, "Named loan input is invalid"
  end

  # schedule_line_for: the calculator's line lookup, so a calculation works
  # each scheduled loan's line out once. only_scheduled: check scheduled
  # loans only (a contractor paycheck posts nothing else from this input).
  def self.validate!(payroll_item, schedule_line_for: nil, only_scheduled: false)
    payroll_item.named_loan_payments.to_h.each do |id, requested|
      loan = payroll_item.employee.employee_loans.find_by(id: id, company_id: payroll_item.company_id)
      next if only_scheduled && !(loan && LoanSchedules.applies?(loan))
      raise ArgumentError, "Loan does not belong to this employee and client" unless loan
      amount = BigDecimal(requested.to_s)
      raise ArgumentError, "#{loan.name}: repayment must be zero or greater" unless amount.finite? && amount >= 0
      next unless amount.positive?
      next validate_scheduled!(loan, payroll_item, amount, schedule_line_for) if LoanSchedules.applies?(loan)
      unless loan.active? && loan.repayment_schedule_active_on?(payroll_item.pay_period.pay_date) &&
          loan.scheduled_payment_for(pay_date: payroll_item.pay_period.pay_date, requested_amount: amount).positive?
        raise ArgumentError, "#{loan.name}: repayment is not active for this pay date; review the saved loan schedule"
      end
    end
  end

  # A worksheet amount for a scheduled loan may lower or skip the target,
  # never exceed it (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.3 step 2).
  def self.validate_scheduled!(loan, payroll_item, amount, schedule_line_for)
    pay_period = payroll_item.pay_period
    unless LoanSchedules.eligible?(loan, pay_date: pay_period.pay_date, payroll_item: payroll_item)
      raise ArgumentError, "#{loan.name}: repayment is not active for this pay date; review the saved loan schedule"
    end

    line = schedule_line_for ? schedule_line_for.call(loan) : LoanSchedules::RunContext.new(pay_period).line_for(loan, payroll_item: payroll_item)
    raise ArgumentError, LoanSchedules.not_scheduled_message(loan) if line.nil? || line.target.zero?
    raise ArgumentError, LoanSchedules.over_target_message(loan, line) if amount > line.target
  end
  private_class_method :validate_scheduled!

  def self.options(pay_period)
    items = pay_period.payroll_items.includes(:payroll_item_deductions).index_by(&:employee_id)
    context = LoanSchedules::RunContext.new(pay_period)
    saved_lines = PayrollItemLoanScheduleLine.where(pay_period_id: pay_period.id).index_by { |line| [ line.payroll_item_id, line.employee_loan_id ] }
    calendars = {}
    EmployeeLoan.where(company_id: pay_period.company_id).includes(:employee, :deduction_type).order(:employee_id, :id).map do |loan|
      item = items[loan.employee_id]
      explicit = item ? item.named_loan_payments.to_h : {}
      requested = explicit[loan.id.to_s]
      applied = item&.payroll_item_deductions&.select { |row| row.employee_loan_id == loan.id }&.sum { |row| row.amount.to_d }
      next scheduled_option(loan, pay_period, item, context, saved_lines, requested, applied, calendars) if LoanSchedules.applies?(loan)

      eligible = loan.active? && loan.repayment_schedule_active_on?(pay_period.pay_date) &&
        loan.scheduled_payment_for(pay_date: pay_period.pay_date, requested_amount: 1).positive?
      { employee_id: loan.employee_id, loan_id: loan.id, name: loan.name,
        tracking_mode: loan.tracking_mode, current_balance: loan.current_balance&.to_f,
        scheduled_amount: loan.scheduled_payment_for(pay_date: pay_period.pay_date, requested_amount: scheduled_request(loan, pay_period.pay_date)).to_f,
        eligible: eligible, unavailable_reason: eligible ? nil : "Loan schedule is not active for this pay date",
        current_amount: applied&.to_f, mode: requested.nil? ? "default" : "override", requested_amount: requested&.to_d&.to_f }
    end
  end

  # The worksheet row for a scheduled loan (§6.3, R2-S4). eligible comes from
  # the predicate, not from the target: a first payday shows "Not deducted
  # this payday", not "not active". After calculation the saved line gives
  # taken and short.
  def self.scheduled_option(loan, pay_period, item, context, saved_lines, requested, applied, calendars)
    eligible = LoanSchedules.eligible?(loan, pay_date: pay_period.pay_date, payroll_item: item)
    line = eligible ? context.line_for(loan, payroll_item: item) : nil
    saved = item && saved_lines[[ item.id, loan.id ]]
    target = line ? line.target.to_d : 0.to_d
    taken = saved&.taken&.to_d
    {
      employee_id: loan.employee_id, loan_id: loan.id, name: loan.name,
      tracking_mode: loan.tracking_mode, current_balance: loan.current_balance&.to_f,
      scheduled_amount: target.to_f, eligible: eligible,
      unavailable_reason: eligible ? nil : "Loan schedule is not active for this pay date",
      current_amount: applied&.to_f, mode: requested.nil? ? "default" : "override", requested_amount: requested&.to_d&.to_f,
      deduction_schedule: loan.deduction_schedule,
      slot_status: line&.slot_status, blocked_reason: line&.blocked_reason,
      line_scheduled_amount: line&.scheduled_amount&.to_f,
      carried_amount: line&.carried_in&.to_f, carried_from: line&.carried_from || [],
      missed: line&.missed || [], missed_amount: line&.missed_amount&.to_f,
      target: target.to_f, taken: taken&.to_f, short: taken && (saved.target.to_d - taken).to_f,
      next_scheduled_payday: LoanSchedules::NextPayday.for(loan, after: pay_period, calendars: calendars)&.iso8601
    }
  rescue ArgumentError => e
    # Switch off with a scheduled loan: calculation fails closed with the
    # same message; the worksheet shows it instead of an amount.
    { employee_id: loan.employee_id, loan_id: loan.id, name: loan.name, tracking_mode: loan.tracking_mode,
      current_balance: loan.current_balance&.to_f, scheduled_amount: 0.0, eligible: false, unavailable_reason: e.message,
      current_amount: applied&.to_f, mode: requested.nil? ? "default" : "override", requested_amount: requested&.to_d&.to_f,
      deduction_schedule: loan.deduction_schedule }
  end
  private_class_method :scheduled_option

  def self.scheduled_request(loan, pay_date)
    return loan.payment_amount if loan.payment_amount.present?
    legacy = loan.employee.employee_deductions.active.find_by(deduction_type_id: loan.deduction_type_id) if loan.deduction_type_id
    return legacy.amount if legacy && !legacy.is_percentage?
    assignment = loan.employee_payroll_fields.active.effective_on(pay_date).includes(:payroll_field_definition).first
    return 0 unless assignment
    assignment.amount || assignment.payroll_field_definition.default_amount || 0
  end
end
