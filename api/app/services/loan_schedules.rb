# frozen_string_literal: true

# Scheduled loan deductions (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md). A loan
# deducts on every payday (the default, today's behavior) or on the second
# payday of each month, with short or skipped amounts carried forward.
#
# PR 1 ships the schema, the ledger and the company switch only. Nothing can
# put a loan on a schedule yet, so every loan stays on every payday.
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
