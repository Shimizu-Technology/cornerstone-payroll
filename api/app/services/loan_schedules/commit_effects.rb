# frozen_string_literal: true

module LoanSchedules
  # Approve and commit checks and ledger writes for scheduled loans
  # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.5).
  #
  # Step 1 recomputes every expected line from data reloaded under the
  # commit's locks and requires it to match the saved line exactly, and each
  # paycheck row to equal the line's taken amount. Step 2 writes the dues.
  # Steps 3 and 4 (the configuration guard and record_payment!) then use the
  # lines step 1 checked; nothing after step 1 works a line out again, because
  # writing a due moves its amount from scheduled_amount into carried_in.
  class CommitEffects
    class Changed < StandardError; end

    def initialize(pay_period)
      @pay_period = pay_period
    end

    # Steps 1 and 2. Returns { payroll_item_id => { employee_loan_id => saved line } }.
    def apply!
      checked = validate!
      write_dues!(checked)
      checked
    end

    # Step 1 (also run by approve, without the loan locks).
    def validate!
      items = @pay_period.payroll_items.financially_reportable.includes(:employee, :payroll_item_deductions).order(:id).to_a
      loans = EmployeeLoan.where(employee_id: items.map(&:employee_id), deduction_schedule: SECOND_PAYDAY_OF_MONTH)
        .includes(:employee).order(:id).to_a.group_by(&:employee_id)
      saved = PayrollItemLoanScheduleLine.where(pay_period_id: @pay_period.id, payroll_item_id: items.map(&:id))
        .includes(employee_loan: :employee).to_a
      return {} if loans.empty? && saved.empty?

      context = RunContext.new(@pay_period)
      items_by_id = items.index_by(&:id)
      expected = {}
      items.each do |item|
        loans.fetch(item.employee_id, []).each do |loan|
          line = context.line_for(loan, payroll_item: item)
          expected[[ item.id, loan.id ]] = line if line
        end
      end
      saved_by_key = saved.index_by { |line| [ line.payroll_item_id, line.employee_loan_id ] }

      changed_keys = (expected.keys - saved_by_key.keys) + (saved_by_key.keys - expected.keys)
      if changed_keys.any?
        names = changed_keys.map do |key|
          loan_id = key.last
          loan = saved_by_key[key]&.employee_loan || loans.values.flatten.find { |candidate| candidate.id == loan_id }
          loan ? "#{loan.name} for #{loan.employee.full_name}" : "loan ##{loan_id}"
        end
        raise Changed, "Scheduled loans changed since this payroll was calculated (#{names.uniq.sort.join(', ')}). " \
          "Unapprove and recalculate this payroll before committing."
      end

      checked = Hash.new { |hash, key| hash[key] = {} }
      expected.each do |(item_id, loan_id), line|
        record = saved_by_key.fetch([ item_id, loan_id ])
        loan_name = record.employee_loan.name
        unless line.comparable == Line.from_record(record).comparable
          raise Changed, "#{loan_name}: repayment schedule changed. Unapprove and recalculate this payroll before committing."
        end
        row_amount = items_by_id.fetch(item_id).payroll_item_deductions
          .select { |row| row.employee_loan_id == loan_id && !row.employer_contribution? }.sum(0.to_d) { |row| row.amount.to_d }
        if row_amount != record.taken.to_d || record.taken.to_d > record.target.to_d
          raise Changed, "#{loan_name}: the paycheck amount changed since calculation. Unapprove and recalculate this payroll before committing."
        end
        checked[item_id][loan_id] = record
      end
      checked.default_proc = nil
      checked
    end

    private

    # Step 2: this month's installment for each scheduled line, and each
    # covered missed month on its own month. One commit writes at most one
    # due per loan and month: a second one (a line that lists its own month as
    # missed, or two lines for one loan) is refused, never taken as a retry.
    # A due already there from before this commit must be this run's own with
    # the same amount (an idempotent retry); otherwise the commit is refused.
    def write_dues!(checked)
      written = Set.new
      checked.values.flat_map(&:values).each do |line|
        loan = EmployeeLoan.find(line.employee_loan_id)
        dues = []
        if line.slot_status == "scheduled" && line.scheduled_amount.to_d.positive?
          dues << [ line.slot_month, @pay_period.pay_date, line.scheduled_amount.to_d ]
        end
        Array(line.missed).each do |entry|
          next unless entry["covered"] && entry["amount"].to_d.positive?

          dues << [ Date.iso8601(entry["month"].to_s), Date.iso8601(entry["slot_pay_date"].to_s), entry["amount"].to_d ]
        end
        dues.each do |month, slot_pay_date, amount|
          unless written.add?([ loan.id, month ])
            raise Changed, "#{loan.name}: #{month.strftime('%B %Y')}'s scheduled installment is on this payroll twice. " \
              "Unapprove and recalculate this payroll before committing."
          end

          write_due!(loan, month, slot_pay_date, amount)
        end
      end
    end

    def write_due!(loan, month, slot_pay_date, amount)
      existing = EmployeeLoanScheduleEntry.find_by(employee_loan_id: loan.id, entry_type: "due", due_month: month)
      if existing
        return if existing.pay_period_id == @pay_period.id && existing.amount.to_d == amount.round(2)

        raise Changed, "#{loan.name}: #{month.strftime('%B %Y')}'s scheduled installment was already recorded on another payroll. " \
          "Unapprove and recalculate this payroll before committing."
      end

      Ledger.append!(loan, entry_type: "due", amount: amount.round(2), due_month: month, slot_pay_date: slot_pay_date,
        pay_period: @pay_period)
    end
  end
end
