# frozen_string_literal: true

module RemittanceSettlements
  class FitCheckStatus
    FIT_CATEGORY = "guam_income_tax_withheld"

    # Called while the company lock is held, before connecting or numbering a check.
    def self.for(period, automatic_check_exists:)
      authority = PayrollLiabilityPostingService::GUAM_DRT
      if RemittanceSettlement.unresolved_for_period(period, category: FIT_CATEGORY, authority:).exists?
        return { error: "Recorded FIT proof is unresolved. Apply, correct or withdraw it in the Liability Center before generating a FIT check." }
      end

      return if automatic_check_exists

      reversed = PayrollLiabilityPosting.reversals.select(:source_posting_id)
      entries = PayrollLiabilityEntry.where(company_id: period.company_id, category: FIT_CATEGORY, authority:)
        .joins(:payroll_liability_posting)
        .merge(PayrollLiabilityPosting.source_postings.where(pay_period_id: period.id).where.not(id: reversed))
      allocations = PayrollLiabilityCheckAllocation.where(company_id: period.company_id, payroll_liability_entry_id: entries.select(:id))
        .where(non_employee_check_id: NonEmployeeCheck.active.where(company_id: period.company_id).select(:id))
      applications = RemittanceSettlementApplication.active.where(company_id: period.company_id,
        non_employee_check_id: allocations.select(:non_employee_check_id))
      settlement_id = applications.order(:id).pick(:settlement_id)
      return unless settlement_id

      covered = allocations.where(non_employee_check_id: applications.select(:non_employee_check_id)).sum(:amount)
      if covered >= entries.sum(:amount)
        { message: "FIT for this period is recorded by settlement ##{settlement_id}. No check needed.", created: false, number_assigned: false }
      elsif allocations.sum(:amount) >= entries.sum(:amount)
        { error: "FIT is covered by settlement ##{settlement_id} and other payments. Review the existing payments before generating a check." }
      else
        { error: "Part of this FIT is recorded by settlement ##{settlement_id}. Use Record payment for the rest." }
      end
    end
  end
end
