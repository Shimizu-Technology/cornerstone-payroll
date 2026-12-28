# frozen_string_literal: true

# Used inside the transaction and locks that voided the original check, so
# Taxes owed can only see the old reservation or the replacement reservation.
class ReplaceLiabilityCheck
  CHECK_FIELDS = %w[
    company_id pay_period_id payable_to amount check_type payment_method payment_period_type
    memo description reference_number tax_year tax_quarter tax_month due_date payee_employee_id
    auto_generated_type
  ].freeze
  LINE_FIELDS = %w[position description reference_number service_period amount].freeze

  def self.call(original:, actor:)
    if original.pay_period_id && original.pay_period.voided?
      raise ArgumentError, "Cannot create a payment for a voided payroll"
    end

    allocations = original.payroll_liability_check_allocations.includes(payroll_liability_entry: :payroll_liability_posting)
    amounts = allocations.to_h { |row| [ row.payroll_liability_entry_id, row.amount ] }
    lines = allocations.group_by do |row|
      entry = row.payroll_liability_entry
      [ entry.payroll_liability_posting.pay_period_id, entry.category ]
    end.transform_values { |rows| rows.sum(&:amount) }

    replacement = NonEmployeeCheck.new(
      original.attributes.slice(*CHECK_FIELDS).merge(
        created_by: actor,
        line_items_attributes: original.line_items.map { |line| line.attributes.slice(*LINE_FIELDS) }
      )
    )
    if NonEmployeeCheckDuplicateFinder.find(replacement)
      raise ArgumentError, "A similar payment already exists. Review it on Taxes owed before replacing this check."
    end
    replacement.save!
    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: replacement, entry_ids: amounts.keys, line_amounts: lines)
    unless replacement.payroll_liability_check_allocations.pluck(:payroll_liability_entry_id, :amount).to_h == amounts
      raise PayrollLiabilityCheckAllocationService::Error, "The original tax amounts could not be reserved again. Review the amounts on Taxes owed."
    end

    AuditLog.record!(user: actor, company_id: original.company_id, action: "non_employee_checks#replace_liability_check",
      record_type: "non_employee_checks", record_id: replacement.id, subject_name: replacement.payable_to,
      metadata: { original_payment_id: original.id, original_check_number: original.check_number })
    replacement
  end
end
