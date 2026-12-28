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
  VOID_INSTEAD = "To void this check without making a new one, choose Void."

  def self.call(original:, actor:)
    if original.pay_period_id && original.pay_period.voided?
      raise ArgumentError, "Cannot create a payment for a voided payroll"
    end

    # Empty for a federal income tax check made before its payroll's taxes were
    # on Taxes owed.
    amounts = original.payroll_liability_check_allocations.pluck(:payroll_liability_entry_id, :amount).to_h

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
    if amounts.any?
      PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: replacement, entry_ids: amounts.keys, exact_amounts: amounts)
    else
      link_posted_taxes!(replacement, actor)
    end
    if amounts.any? && replacement.payroll_liability_check_allocations.pluck(:payroll_liability_entry_id, :amount).to_h != amounts
      raise PayrollLiabilityCheckAllocationService::Error, "The original tax amounts could not be reserved again. Review the amounts on Taxes owed."
    end

    AuditLog.record!(user: actor, company_id: original.company_id, action: "non_employee_checks#replace_liability_check",
      record_type: "non_employee_checks", record_id: replacement.id, subject_name: replacement.payable_to,
      metadata: { original_payment_id: original.id, original_check_number: original.check_number })
    replacement
  end

  # The original reserved nothing, so Taxes owed may still offer this payroll's
  # tax, or another payment may already cover it. The new check reserves it, or
  # isn't made. With nothing posted there is nothing to reserve, and nothing for
  # Taxes owed to offer.
  def self.link_posted_taxes!(replacement, actor)
    period = replacement.pay_period
    reversed = PayrollLiabilityPosting.reversals.select(:source_posting_id)
    return unless period && period.payroll_liability_postings.source_postings.where.not(id: reversed).exists?

    PayrollLiabilityFitPaymentConnector.connect!(non_employee_check: replacement, pay_period: period, actor:)
    # The payroll's taxes are posted, with no income tax among them to pay.
    raise PayrollLiabilityCheckAllocationService::InsufficientBalanceError if replacement.payroll_liability_check_allocations.none?
  rescue PayrollLiabilityCheckAllocationService::InsufficientBalanceError
    raise ArgumentError, "Nothing was changed. The tax on this check is already on another payment, or the payroll owes less than this check. " \
      "Look at this payroll on Taxes owed first. #{VOID_INSTEAD}"
  rescue PayrollLiabilityCheckAllocationService::Error => e
    raise ArgumentError, "Nothing was changed. #{e.message.delete_suffix(".")}. #{VOID_INSTEAD}"
  end
  private_class_method :link_posted_taxes!
end
