# frozen_string_literal: true

module LoanSchedules
  # Saves a paycheck's scheduled-loan lines after it is calculated
  # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.3 step 6): one row for every
  # eligible scheduled loan of the employee, whatever its status. Lines are
  # rebuilt on every calculation; approve freezes them. The database refuses
  # a line change on a run that isn't a never-committed draft or calculated
  # run (PR 1's freeze trigger), so a workflow that recalculates an approved
  # run invalidates the approval first; this names that step instead of
  # surfacing the trigger's error.
  module Lines
    EDITABLE_STATUSES = %w[draft calculated].freeze

    module_function

    # computed: [{ line: LoanSchedules::Line, taken:, requested: }]
    def sync!(payroll_item, computed)
      computed = Array(computed)
      return if computed.empty? && !PayrollItemLoanScheduleLine.where(payroll_item_id: payroll_item.id).exists?

      run = PayPeriod.find(payroll_item.pay_period_id)
      unless run.status.in?(EDITABLE_STATUSES) && run.committed_at.nil?
        raise ArgumentError, "Scheduled loan lines can't change on an approved or committed payroll. " \
          "Unapprove this payroll before recalculating it."
      end

      PayrollItemLoanScheduleLine.where(payroll_item_id: payroll_item.id).delete_all
      computed.each do |row|
        line = row.fetch(:line)
        PayrollItemLoanScheduleLine.create!(
          line.record_attributes.merge(
            payroll_item: payroll_item, pay_period_id: payroll_item.pay_period_id,
            taken: row.fetch(:taken).to_d.round(2), requested: row[:requested]&.to_d&.round(2)
          )
        )
      end
    end
  end
end
