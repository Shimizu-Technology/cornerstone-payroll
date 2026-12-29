# frozen_string_literal: true

module LoanSchedules
  # Locks for creating and editing a loan (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md
  # §6.2, §8). Putting a loan on a schedule, changing its schedule or editing
  # a scheduled loan needs the switch on and holds the activation, so it
  # serializes with ModuleSwitch.turn_off!. Editing an every-payday loan that
  # still carries an amount (left by a void) takes the same locks without
  # needing the switch. Every other loan write runs as it does today.
  module LoanSettings
    module_function

    def with_write_locks(company:, attributes:, loan: nil, &block)
      requested = attributes.to_h.symbolize_keys[:deduction_schedule].presence
      current = loan&.deduction_schedule || EVERY_PAYDAY
      scheduled_write = (requested.present? && requested != current) || current == SECOND_PAYDAY_OF_MONTH

      if scheduled_write
        LoanSchedules.with_open_switch!(company) { block.call }
      elsif loan&.persisted? && loan.schedule_entries.exists?
        LoanSchedules.with_schedule_locks(company) { block.call }
      else
        block.call
      end
    end

    # The loan detail's "Scheduled deductions" panel (§6.3).
    def detail(loan)
      owed = Ledger.owed(loan)
      entries = loan.schedule_entries.includes(:pay_period, :recorded_by).order(:id).to_a
      next_run = PayPeriod.new(company: loan.company, pay_date: PayrollBusinessClock.today)
      {
        deduction_schedule: loan.deduction_schedule,
        switch_on: ModuleSwitch.on?(loan.company, SCHEDULE_KEY),
        carried_amount: format("%.2f", owed),
        carried_from: Ledger.carried_from(loan).map { |entry| { pay_date: entry[:pay_date].iso8601, amount: format("%.2f", entry[:amount]) } },
        next_scheduled_payday: LoanSchedules.applies?(loan) ? NextPayday.for(loan, after: next_run)&.iso8601 : nil,
        warnings: warnings(loan, owed),
        months: Ledger.month_history(loan),
        entries: entries.map do |entry|
          {
            id: entry.id, entry_type: entry.entry_type, amount: format("%.2f", entry.amount), due_month: entry.due_month&.iso8601,
            slot_pay_date: entry.slot_pay_date&.iso8601, pay_period_id: entry.pay_period_id,
            pay_date: entry.pay_period&.pay_date&.iso8601, loan_transaction_id: entry.loan_transaction_id,
            reason: entry.reason, recorded_by: entry.recorded_by&.name, created_at: entry.created_at.iso8601
          }
        end
      }
    end

    # Why a carried amount isn't being collected. A scheduled loan that isn't
    # eligible today (§4.3: its payroll deduction ended or is inactive, or a
    # contractor's loan has no active payroll field) gets no line, so its
    # carry waits.
    def warnings(loan, owed, today: PayrollBusinessClock.today)
      return [] unless owed.positive?

      if !LoanSchedules.applies?(loan)
        [ { code: "carried_on_every_payday",
            message: "#{loan.name} has #{LoanSchedules.money(owed)} carried from earlier paydays. Every-payday payrolls take only the regular deduction, not the carried amount. " \
              "If the balance falls below the carried amount, the carried amount drops to match. " \
              "Waive it, or switch the loan back to the second payday to collect it." } ]
      elsif !loan.active?
        [ { code: "carried_not_eligible",
            message: "#{loan.name} has #{LoanSchedules.money(owed)} carried. It isn't collected while the loan is #{loan.status.humanize.downcase}." } ]
      elsif loan.first_deduction_date.present? && loan.first_deduction_date > today
        [ { code: "carried_not_eligible",
            message: "#{loan.name} has #{LoanSchedules.money(owed)} carried. It is collected from the first deduction date, " \
              "#{loan.first_deduction_date.strftime('%b %-d, %Y')}." } ]
      elsif loan.balance_as_of.present? && loan.balance_as_of > today
        [ { code: "carried_not_eligible",
            message: "#{loan.name} has #{LoanSchedules.money(owed)} carried. It is collected from the balance date, " \
              "#{loan.balance_as_of.strftime('%b %-d, %Y')}." } ]
      elsif !LoanSchedules.eligible?(loan, pay_date: today)
        [ { code: "carried_not_eligible",
            message: "#{loan.name} has #{LoanSchedules.money(owed)} carried. It isn't collected while the loan has no active " \
              "payroll deduction. Restart its deduction, or waive the carried amount." } ]
      else
        []
      end
    end
  end
end
