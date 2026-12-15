# frozen_string_literal: true

module CertifiedPayroll
  # What a correction run inherits from the runs it replaces
  # (docs/certified-payroll/CALCULATION_DESIGN.md §1.4 step 7, §5.2 G7).
  # Lineage comes from the run plus the employee, never from the paycheck's own
  # links: deleting and recreating a copied draft paycheck drops its origin
  # link and copied snapshot, but the run still replaces the same pay.
  module Lineage
    MAX_GENERATIONS = 50

    module_function

    # Every earlier generation of a run, walking back through both links a
    # correction keeps: each run's source_pay_period_id, and any run whose
    # superseded_by_id points at it.
    def ancestor_ids(run)
      seen = Set[run.id]
      frontier = [ run.id ]
      MAX_GENERATIONS.times do
        parents = PayPeriod.where(company_id: run.company_id, id: PayPeriod.where(id: frontier).select(:source_pay_period_id))
          .or(PayPeriod.where(company_id: run.company_id, superseded_by_id: frontier)).pluck(:id) - seen.to_a
        return (seen.to_a - [ run.id ]).sort if parents.empty?

        seen.merge(parents)
        frontier = parents
      end
      raise CalculationError, "This payroll has been corrected too many times to trace its earlier pay. Ask support to review it."
    end

    # The employee was paid from native clock time on an earlier generation:
    # native-clock allocations or a native timekeeping record on that paycheck.
    def native?(run, employee_id)
      ids = ancestor_ids(run)
      return false if ids.empty?

      items = PayrollItem.where(pay_period_id: ids, employee_id: employee_id)
      PayrollTimeAllocation.native_clock.where(payroll_item_id: items.select(:id)).exists? ||
        items.where("timekeeping_context_snapshot ? 'native_time_pay_authorization_id'").exists?
    end

    # The employees whose copied paychecks carried certified pay (frozen lines
    # or the marker), for a correction run. The same items the copy took.
    def certified_employee_ids(run)
      return [] unless run.correction_status == "correction" && run.source_pay_period_id

      source = PayPeriod.find_by(id: run.source_pay_period_id, company_id: run.company_id)
      return [] unless source

      items = PayPeriodCorrectionService.copy_source_for(source).payroll_items.where(payroll_reversed_at: nil).reportable
      items.where(id: PayrollItemCertifiedLine.select(:payroll_item_id)).or(items.where.not(certified_calculated_at: nil))
        .distinct.pluck(:employee_id).sort
    end
  end
end
