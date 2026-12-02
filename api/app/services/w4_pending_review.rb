# frozen_string_literal: true

# Only participants in the saved run count. Historical correction checks keep
# the W-4 that governed the original payment.
class W4PendingReview
  Entry = Data.define(:request, :due_on) do
    def employee = request.employee

    def overdue_message
      "Review #{employee.full_name}'s W-4 received #{request.w4_timing.received_on.strftime('%b %-d')}. By law it applies to this payroll."
    end

    def notice
      apply_by = request.w4_timing.timing.runs.find { |run| !run.predicted? && run.pay_date >= due_on }
      payroll = if apply_by
        "the #{apply_by.pay_date.strftime('%b %-d')} payroll"
      else
        "payroll paid on or after #{due_on.strftime('%b %-d')}"
      end
      "#{employee.full_name} has a W-4 waiting for review. It can wait until #{payroll}."
    end
  end

  def self.for_run(pay_period)
    return [] unless pay_period.pay_date && pay_period.correction_status.in?([ nil, "correction" ])
    return [] if pay_period.training_baseline? || pay_period.retired_history?
    return [] if pay_period.parallel_run? && !pay_period.company.practice_copy?
    return [] unless ModuleSwitch.on?(pay_period.company, W4PaperEntryService::KEY)

    participant_ids = pay_period.payroll_items.financially_reportable.includes(:employee, :correction_for_payroll_item)
      .filter_map do |item|
        next if item.employment_type == "contractor" ||
          item.employee.payroll_compensation_on(pay_period.end_date).employment_type == "contractor" ||
          EmployeeDocumentReadiness.replays_original_w4?(item, pay_period)

        item.employee_id
      end
    EmployeeChangeRequest.w4.pending.where(company_id: pay_period.company_id, employee_id: participant_ids)
      .includes(:employee).map { |request| Entry.new(request: request, due_on: request.w4_timing.due_on) }
  end
end
