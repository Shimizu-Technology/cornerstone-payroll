# frozen_string_literal: true

module PayrollSubmissions
  # After a raise is approved from the client's files, works out that person's
  # paycheck again if this payroll already has one. The same steps as
  # Recalculate on the paycheck (Admin::PayrollItemsController#recalculate).
  # When it can't be worked out, the raise still stands and the paycheck keeps
  # its "recalculate" mark, which holds the payroll until someone does it.
  #
  # The caller holds the company and pay run locks (PayPeriodWorksheetDrafts.with_lock).
  class RaisePaycheck
    REASON = "A raise the client asked for was approved."

    def initialize(run:, employee:, actor:, drafts:)
      @run = run
      @employee = employee
      @actor = actor
      @drafts = drafts
    end

    # A sentence for staff, or nil when there was no paycheck to work out.
    def work_out_again!
      return unless @run && @run.status.in?(PayrollCompensationImpact::OPEN_STATUSES)

      item = @run.payroll_items.find_by(employee_id: @employee.id)
      return unless item && PayrollCompensationImpact.recalculation_required?(item) && PayrollCompensationImpact.applies_to?(item)

      PayrollItem.transaction(requires_new: true) { recalculate!(item) }
      "Their paycheck was worked out again."
    rescue ActiveRecord::StatementInvalid
      raise
    rescue StandardError => error
      Rails.logger.warn("[RaisePaycheck] #{error.class.name}")
      "Their paycheck still has the old pay. Calculate payroll again to update it."
    end

    private

    def recalculate!(item)
      PayrollFrozenLines.release!(@run, reason: REASON)
      # Read again: the raise was just saved through another copy.
      employee = item.association(:employee).reload.target
      @drafts.preserve_through_change!(touched: {})
      PayrollCorrectionPayBasisGuard.validate!(item)
      compensation = employee.payroll_compensation_on(@run.end_date)
      if compensation.hourly_pay_basis? && item.wage_rate_hours.present?
        PayrollWageRateInput.reprice_saved!(item)
      else
        item.clear_wage_rate_hours! unless compensation.hourly_pay_basis?
        item.pay_rate = employee.default_payroll_rate_on(@run.end_date)
      end
      item.employment_type = compensation.employment_type
      item.sync_default_payroll_adjustments!(employee)
      PayrollWageRateInput.prepare_for_recalculation!(item, @run)
      PayrollTimeAllocationService.call!(payroll_item: item, hours_write: HoursSources::Write.new(actor: @actor), prefer_saved_hours: true)
      item.calculate!
      @run.invalidate_calculation!(reason: REASON)
    end
  end
end
