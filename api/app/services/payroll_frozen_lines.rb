# frozen_string_literal: true

# Releases an approved, uncommitted run whose frozen calculation lines a
# workflow is about to rebuild: scheduled-loan lines
# (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.5) and certified lines
# (docs/certified-payroll/CALCULATION_DESIGN.md D12). Every path that edits an
# approved run calls this one wrapper so the two never drift apart. Each acts
# only when its switch is on or the run already has its lines, so other
# companies keep today's order exactly. Returns true when the run was released.
module PayrollFrozenLines
  module_function

  def release!(pay_period, reason:)
    loans = LoanSchedules.release_frozen_lines!(pay_period, reason: reason)
    certified = CertifiedPayroll::Lines.release_frozen_lines!(pay_period, reason: reason)
    loans || certified
  end
end
