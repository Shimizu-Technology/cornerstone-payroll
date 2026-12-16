# frozen_string_literal: true

module LoanSchedules
  # Reads and appends the append-only schedule ledger
  # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.1, §3.4):
  #
  #   owed = Σ due + Σ payment_reversal + Σ waiver_reversal − Σ payment − Σ waiver
  #
  # Invariants, checked under the loan row lock on every append: payment
  # reversals never exceed payments and waiver reversals never exceed waivers
  # (so credits stay ≥ 0 and owed never exceeds total dues), owed ≥ 0, and for
  # a balance-tracked loan owed ≤ current_balance.
  class Ledger
    class InvariantViolation < StandardError; end

    SIGNS = {
      "due" => 1, "payment_reversal" => 1, "waiver_reversal" => 1,
      "payment" => -1, "waiver" => -1
    }.freeze

    class << self
      # During a commit, the run being committed and any entry it already
      # wrote are left out (R2-B1). Leaving a run out can leave more credit
      # than dues: a waiver with no run, recorded after the run, applied to
      # that run's due. Credit left after every remaining due is covered isn't
      # carried as a negative amount, so the excluded owed stops at zero and
      # always equals the sum of carried_from for the same view.
      def owed(loan, excluding_pay_period_id: nil)
        owed = owed_from(sums(loan, excluding_pay_period_id: excluding_pay_period_id))
        excluding_pay_period_id ? [ owed, 0.to_d ].max : owed
      end

      # The uncovered dues, oldest first, with the pay date of the payday each
      # belonged to: total credits are applied to dues by month. Frozen into a
      # calculation line so a posted stub never changes later.
      def carried_from(loan, excluding_pay_period_id: nil)
        rows = entries(loan, excluding_pay_period_id: excluding_pay_period_id).to_a
        credits = rows.reject(&:due?).sum(0.to_d) { |entry| -SIGNS.fetch(entry.entry_type) * entry.amount }
        raise InvariantViolation, "#{loan.name}: more reversed than was paid or waived" if credits.negative?

        rows.select(&:due?).sort_by { |entry| [ entry.due_month, entry.id ] }.filter_map do |due|
          applied = [ credits, due.amount ].min
          credits -= applied
          left = due.amount - applied
          { pay_date: due.slot_pay_date, amount: left.round(2) } if left.positive?
        end
      end

      # Month by month for the loan detail (§6.3): each due with what was
      # paid and waived against it. Net payments are applied to dues oldest
      # first, then net waivers, the way carried_from applies all credits.
      def month_history(loan)
        rows = entries(loan, excluding_pay_period_id: nil).to_a
        net = ->(plus, minus) { rows.select { |entry| entry.entry_type == plus }.sum(0.to_d, &:amount) - rows.select { |entry| entry.entry_type == minus }.sum(0.to_d, &:amount) }
        paid = net.call("payment", "payment_reversal")
        waived = net.call("waiver", "waiver_reversal")
        rows.select(&:due?).sort_by { |entry| [ entry.due_month, entry.id ] }.map do |due|
          from_paid = [ [ paid, 0.to_d ].max, due.amount ].min
          paid -= from_paid
          from_waived = [ [ waived, 0.to_d ].max, due.amount - from_paid ].min
          waived -= from_waived
          { month: due.due_month.iso8601, slot_pay_date: due.slot_pay_date.iso8601, pay_period_id: due.pay_period_id,
            scheduled: format("%.2f", due.amount), paid: format("%.2f", from_paid), waived: format("%.2f", from_waived),
            open: format("%.2f", due.amount - from_paid - from_waived) }
        end
      end

      # Appends one entry under the loan row lock and re-checks the invariants
      # in the same transaction, so a write that breaks them rolls back. A
      # savepoint (requires_new) rolls the entry back even inside a caller's
      # transaction that rescues the error. The loan must have no unsaved
      # changes (the lock reloads it).
      def append!(loan, **attributes)
        EmployeeLoan.transaction(requires_new: true) do
          loan.lock!
          entry = EmployeeLoanScheduleEntry.create!(attributes.merge(employee_loan: loan))
          check_invariants!(loan)
          entry
        end
      end

      def check_invariants!(loan)
        sums = sums(loan)
        { "payment_reversal" => "payment", "waiver_reversal" => "waiver" }.each do |reversal, original|
          next unless sums.fetch(reversal) > sums.fetch(original)

          raise InvariantViolation, "#{loan.name}: more #{original}s reversed than were recorded"
        end
        owed = owed_from(sums)
        raise InvariantViolation, "#{loan.name}: carried amount can't be below $0.00" if owed.negative?
        return unless loan.balance_tracked? && owed > loan.current_balance.to_d

        raise InvariantViolation,
          "#{loan.name}: carried amount #{format('$%.2f', owed)} can't be more than the balance #{format('$%.2f', loan.current_balance)}"
      end

      private

      # Σ amount by entry type, every type present.
      def sums(loan, excluding_pay_period_id: nil)
        totals = entries(loan, excluding_pay_period_id: excluding_pay_period_id).group(:entry_type).sum(:amount)
        SIGNS.keys.index_with { |type| totals.fetch(type, 0).to_d }
      end

      def owed_from(sums)
        SIGNS.sum(0.to_d) { |type, sign| sign * sums.fetch(type) }.round(2)
      end

      # Leaving out a run also leaves out any reversal of that run's entries,
      # so every reversal counted has its payment or waiver counted too.
      def entries(loan, excluding_pay_period_id:)
        scope = EmployeeLoanScheduleEntry.where(employee_loan_id: loan.id)
        return scope unless excluding_pay_period_id

        excluded = EmployeeLoanScheduleEntry.where(employee_loan_id: loan.id, pay_period_id: excluding_pay_period_id)
        kept = scope.where("pay_period_id IS NULL OR pay_period_id <> ?", excluding_pay_period_id)
        kept.where(reverses_entry_id: nil).or(kept.where.not(reverses_entry_id: excluded.select(:id)))
      end
    end
  end
end
