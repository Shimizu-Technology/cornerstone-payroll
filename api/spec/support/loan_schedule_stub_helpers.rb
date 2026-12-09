# frozen_string_literal: true

# Synthetic frozen loan schedule lines for pay stub specs
# (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §7).
#
# The payroll_item_loan_schedule_lines_freeze trigger lets a line change only
# while its run is draft or calculated, so the app writes lines during
# calculation and they freeze at approval. These helpers do the same for a
# committed spec run: open the run, write the line, then put the run's frozen
# columns back.
module LoanScheduleStubHelpers
  def frozen_schedule_line!(item:, loan:, activation:, **attributes)
    with_open_loan_schedule_run(item.pay_period) do
      schedule_line!(item: item, loan: loan, activation: activation, **attributes)
    end
  end

  def destroy_frozen_schedule_line!(line)
    with_open_loan_schedule_run(line.pay_period) { line.destroy! }
  end

  def with_open_loan_schedule_run(period)
    frozen = period.reload.attributes.slice("status", "committed_at")
    period.update_columns(status: "calculated", committed_at: nil)
    yield
  ensure
    period.update_columns(frozen) if frozen
  end
end

RSpec.configure { |config| config.include LoanScheduleStubHelpers }
