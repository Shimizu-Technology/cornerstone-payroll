# frozen_string_literal: true

# Scheduled loan deductions (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md). A loan
# deducts on every payday (the default, today's behavior) or on the second
# payday of each month, with short or skipped amounts carried forward.
#
# Every-payday loans run today's code: each hook below starts with applies?.
module LoanSchedules
  SCHEDULE_KEY = ModuleSwitch::LOAN_DEDUCTION_SCHEDULES_KEY
  EVERY_PAYDAY = "every_payday"
  SECOND_PAYDAY_OF_MONTH = "second_payday_of_month"
  SCHEDULES = [ EVERY_PAYDAY, SECOND_PAYDAY_OF_MONTH ].freeze
  OFF_MESSAGE = "Scheduled loan deductions are off for this client."

  module_function

  def applies?(loan)
    loan.deduction_schedule == SECOND_PAYDAY_OF_MONTH
  end

  # The one eligibility predicate (§4.3, R2-B2, R3-S5). Callers without a
  # paycheck (worksheet options, imports, scheduled_payment_for) pass none;
  # the employee's own classification decides the contractor branch then.
  def eligible?(loan, pay_date:, payroll_item: nil, contractor: nil)
    return false unless loan.active?
    return false if loan.first_deduction_date.present? && pay_date < loan.first_deduction_date
    return false if loan.balance_as_of.present? && pay_date < loan.balance_as_of
    return false unless loan.repayment_schedule_active_on?(pay_date)

    contractor = payroll_item ? payroll_item.contractor? : loan.employee.contractor? if contractor.nil?
    return true unless contractor

    # ContractorPayrollCalculator runs only payroll fields (path 2).
    loan.employee_payroll_fields.active.effective_on(pay_date).joins(:payroll_field_definition)
      .where(payroll_field_definitions: { active: true }).exists?
  end

  # What the payroll import services ask scheduled_payment_for for (R2-B5):
  # the full target, carry included, for a scheduled loan.
  def import_request(loan)
    applies?(loan) ? :scheduled : (loan.payment_amount || 0)
  end

  # The amount staff asked for on this paycheck (§5.3 steps 1-2): the
  # worksheet amount, else the active linked payroll field's manual or import
  # amount; nil when the paycheck asks for the default. An explicit 0 skips
  # the loan, so the calculator and PayrollLoanConfigurationGuard read it
  # from here alike.
  def explicit_request(payroll_item, loan)
    named = payroll_item.named_loan_payments.to_h
    return named[loan.id.to_s].to_d if named.key?(loan.id.to_s)

    entry = payroll_item.payroll_field_entries_for_calculation.find do |candidate|
      candidate.active? && candidate.source != "employee_default" && candidate.metadata.to_h["employee_loan_id"].to_i == loan.id
    end
    entry && (entry.metadata.to_h["loan_requested_amount"] || entry.amount).to_d
  end

  def money(amount)
    format("$%.2f", amount.to_d)
  end

  # "Truck loan: at most $150.00 can be taken this payday (scheduled $100.00
  # + carried $50.00)." The split names each part of the target (§5.3).
  def target_split(line)
    parts = []
    parts << "scheduled #{money(line.scheduled_amount)}" if line.scheduled_amount.to_d.positive?
    line.covered_missed.each { |entry| parts << "#{Date.iso8601(entry.fetch('month')).strftime('%B')} #{money(entry.fetch('amount'))}" }
    parts << "carried #{money(line.carried_in)}" if line.carried_in.to_d.positive? && line.target.to_d.positive?
    parts.join(" + ")
  end

  def over_target_message(loan, line)
    "#{loan.name}: at most #{money(line.target)} can be taken this payday (#{target_split(line)})."
  end

  def not_scheduled_message(loan)
    "#{loan.name} deducts on the second payday of each month; this payroll isn't one."
  end

  # The carried amount a loan must clear before stop!, a later first
  # deduction date or a switch to every payday (§3.5).
  def carried_message(loan, owed, action)
    message = "#{loan.name} has #{money(owed)} carried. Collect it on a payroll or waive it before #{action}."
    message += " Turn on scheduled loan deductions to waive or collect it." unless ModuleSwitch.on?(loan.company, SCHEDULE_KEY)
    message
  end

  def off_for_loan_message(loan)
    "#{loan.name} deducts on the second payday of each month, but scheduled loan deductions are off for this client."
  end

  # A copied paycheck must not carry hidden overrides for a scheduled loan
  # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.5, S2, R2-S4): a correction
  # run and a practice copy drop the copied worksheet amounts for scheduled
  # loans, and reset copied payroll-field entries linked to them to the
  # employee default without loan_requested_amount or uncapped_amount.
  # scheduled_loan_ids: ids of the source company's scheduled loans.
  def reset_copied_named_payments(named_loan_payments, scheduled_loan_ids)
    return named_loan_payments if scheduled_loan_ids.empty? || named_loan_payments.blank?

    named_loan_payments.to_h.reject { |loan_id, _amount| scheduled_loan_ids.include?(loan_id.to_i) }
  end

  def reset_copied_field_entry(attributes, scheduled_loan_ids)
    metadata = attributes["metadata"].to_h
    return attributes if scheduled_loan_ids.empty? || !scheduled_loan_ids.include?(metadata["employee_loan_id"].to_i)

    attributes.merge("source" => "employee_default", "metadata" => metadata.except("loan_requested_amount", "uncapped_amount"))
  end

  def scheduled_loan_ids(company_id)
    EmployeeLoan.where(company_id: company_id, deduction_schedule: SECOND_PAYDAY_OF_MONTH).pluck(:id).to_set
  end

  # PR 1's freeze trigger refuses schedule-line writes on an approved run,
  # and calculation rewrites a paycheck's lines. A workflow about to
  # recalculate a paycheck on an approved run calls this first, once that
  # paycheck has cleared the workflow's skip and error checks: it invalidates
  # the approval (as the workflow does anyway afterwards) so the lines can be
  # rebuilt. It acts only when the company's switch is on or the run already
  # has schedule lines, so a company without scheduled loans keeps today's
  # order exactly (the switch-off golden output).
  #
  # It locks and reloads the pay period before acting, so a commit that
  # landed after the caller loaded the record, or a caller holding a stale
  # copy, can't turn a committed run back into a draft or drop the approval
  # history (design doc §3.5). A committed run, or one that can't be edited
  # (a training baseline), is left alone. If the caller's transaction rolls
  # back, the approval comes back with it and the record is reloaded so the
  # caller doesn't keep the draft. Returns true when it released the run.
  def release_frozen_lines!(pay_period, reason:)
    status, committed_at = PayPeriod.where(id: pay_period.id).pick(:status, :committed_at)
    return false unless status == "approved" && committed_at.nil?
    return false unless activation_for(pay_period.company) || PayrollItemLoanScheduleLine.where(pay_period_id: pay_period.id).exists?

    PayPeriod.transaction do
      pay_period.lock!
      next false unless pay_period.approved? && pay_period.committed_at.nil? && pay_period.can_edit?

      pay_period.invalidate_calculation!(reason: reason)
      PayPeriod.current_transaction.after_rollback do
        pay_period.reload
      rescue ActiveRecord::RecordNotFound
        nil # The run was created in the rolled-back transaction too.
      end
      true
    end
  end

  # The open activation for display and calculation reads. Writes lock it
  # through with_open_switch! instead.
  def activation_for(company)
    return unless ModuleSwitch.key_allowed_for_company?(company, SCHEDULE_KEY)

    CompanyModuleSwitch.open.where(company_id: company.id, key: SCHEDULE_KEY).order(:id).last
  end

  # Scheduled-feature writes (§6.2, R2-S3): putting a loan on a schedule or
  # editing a scheduled loan, waivers, run decisions, and a manual payment
  # applied to the carried amount. ModuleSwitch.with_open_locks never raises
  # when the switch is off, so this does. Yields { company:, activation: }.
  def with_open_switch!(company)
    with_schedule_locks(company) do |locked|
      raise ModuleSwitch::Off, OFF_MESSAGE unless locked.fetch(:activation)

      yield locked
    end
  end

  # The same lock chain without the switch check (R3-S2): Organization FOR KEY
  # SHARE -> Company FOR NO KEY UPDATE -> the activation FOR SHARE when the
  # switch is on, so a write here and ModuleSwitch.turn_off! serialize. It
  # guards writes that clear a carry left on an every-payday loan by a void
  # after switch-off (manual payments, mark paid off, payment amount edits),
  # which must work whether or not the switch is on. Yields
  # { company:, activation: } with activation nil when the switch is off.
  # Callers lock the pay period, then the loan, inside the block.
  def with_schedule_locks(company)
    ModuleSwitch.with_open_locks(company, [ SCHEDULE_KEY ], company_lock: "FOR NO KEY UPDATE") do |locked|
      yield({ company: locked.fetch(:company), activation: locked.fetch(:activations)[SCHEDULE_KEY] })
    end
  end
end
