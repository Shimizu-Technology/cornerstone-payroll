# frozen_string_literal: true

module LoanSchedules
  # Waives some or all of a loan's carried amount
  # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.3, §6.3). Any loan with a
  # carry, whatever its schedule now (R2-S2). A waiver drops the catch-up; it
  # never lowers a balance-tracked loan's balance.
  class Waiver
    class Invalid < StandardError; end

    def self.call(...)
      new(...).call
    end

    def initialize(loan:, actor:, reason:, amount: nil)
      @loan = loan
      @actor = actor
      @reason = reason.to_s.strip
      @amount = amount
    end

    def call
      unless PayPeriodLoanScheduleDecision::REASON_LENGTH.cover?(@reason.length)
        raise Invalid, "Enter a reason of 5 to 500 characters"
      end

      LoanSchedules.with_open_switch!(@loan.company) do
        # Lock order (§6.2, §6.5): Organization -> Company -> activation ->
        # affected draft/calculated PayPeriods (by id) -> EmployeeLoan.
        affected_runs = PayPeriod.where(company_id: @loan.company_id, status: %w[draft calculated]).order(:id).lock.to_a
        @loan.lock!
        owed = Ledger.owed(@loan)
        raise Invalid, "#{@loan.name} has no carried amount to waive" unless owed.positive?

        amount = @amount.blank? ? owed : parse_amount!
        raise Invalid, "Waive at most #{LoanSchedules.money(owed)}, the carried amount" if amount > owed

        entry = Ledger.append!(@loan, entry_type: "waiver", amount: amount, reason: @reason, recorded_by: @actor)
        affected_runs.each(&:bump_worksheet_revision!)
        AuditLog.record!(user: @actor, company_id: @loan.company_id, action: "employee_loans#waive_scheduled_carry",
          record_type: "EmployeeLoan", record_id: @loan.id, subject_name: @loan.name,
          metadata: { employee_loan_id: @loan.id, entry_id: entry.id, amount: format("%.2f", amount),
            owed_before: format("%.2f", owed), owed_after: format("%.2f", owed - amount), reason: @reason })
        entry
      end
    end

    private

    def parse_amount!
      amount = BigDecimal(@amount.to_s, exception: false)
      raise Invalid, "Enter a waiver amount greater than $0.00" unless amount&.finite? && amount.positive?
      raise Invalid, "Enter the amount in dollars and cents" unless amount.round(2) == amount

      amount
    end
  end
end
