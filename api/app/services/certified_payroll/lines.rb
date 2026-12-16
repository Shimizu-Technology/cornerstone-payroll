# frozen_string_literal: true

module CertifiedPayroll
  # Saves a paycheck's certified lines after it is calculated
  # (docs/certified-payroll/CALCULATION_DESIGN.md §1.7), the way
  # LoanSchedules::Lines does: delete and reinsert in line order inside the
  # calculate! transaction. An empty set deletes old lines (a paycheck that
  # stopped being certified); nil (a historical recalculation) never reaches
  # here. The database refuses a line change once the run is approved, so a
  # workflow that recalculates an approved run releases it first (D12).
  module Lines
    EDITABLE_STATUSES = %w[draft calculated].freeze

    module_function

    def sync!(payroll_item, lines)
      lines = Array(lines)
      return if lines.empty? && !PayrollItemCertifiedLine.where(payroll_item_id: payroll_item.id).exists?

      run = PayPeriod.find(payroll_item.pay_period_id)
      unless run.status.in?(EDITABLE_STATUSES) && run.committed_at.nil?
        raise ArgumentError, "Certified lines can't change on an approved or committed payroll. " \
          "Unapprove this payroll before recalculating it."
      end

      PayrollItemCertifiedLine.where(payroll_item_id: payroll_item.id).delete_all
      lines.sort_by(&:line_index).each do |line|
        PayrollItemCertifiedLine.create!(line.record_attributes.merge(payroll_item_id: payroll_item.id))
      end
    end

    # The canonical payloads saved for a paycheck, in line order.
    def saved(payroll_item)
      PayrollItemCertifiedLine.where(payroll_item_id: payroll_item.id).in_line_order.map { |row| Line.from_record(row) }
    end

    # Invalidate an approved, uncommitted, editable run's approval so its
    # certified lines can be rebuilt, when the switch is open or the run has
    # lines. Returns true when it released the run.
    def release_frozen_lines!(pay_period, reason:)
      status, committed_at = PayPeriod.where(id: pay_period.id).pick(:status, :committed_at)
      return false unless status == "approved" && committed_at.nil?
      return false unless PaycheckCalculation.activation_for(pay_period.company) ||
        PayrollItemCertifiedLine.where(pay_period_id: pay_period.id).exists?

      PayPeriod.transaction do
        pay_period.lock!
        next false unless pay_period.approved? && pay_period.committed_at.nil? && pay_period.can_edit?

        pay_period.invalidate_calculation!(reason: reason)
        PayPeriod.current_transaction.after_rollback do
          pay_period.reload
        rescue ActiveRecord::RecordNotFound
          nil
        end
        true
      end
    end
  end
end
