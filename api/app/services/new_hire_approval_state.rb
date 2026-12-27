# frozen_string_literal: true

# Where a client-added new hire stands with the firm, for the status badge.
# portal_pending_approval stays true after a rejection on purpose (the client
# corrects and resubmits the same record), so it can't say this alone.
#
#   "waiting"      inactive, portal_pending_approval, latest create request pending
#   "not_approved" inactive, portal_pending_approval, latest create request rejected
#   nil            anyone else
class NewHireApprovalState
  WAITING = "waiting"
  NOT_APPROVED = "not_approved"

  # One query for the whole page. Returns { employee_id => state }.
  def self.for(employees)
    candidates = Array(employees).select { |employee| candidate?(employee) }
    return {} if candidates.empty?

    latest = EmployeeChangeRequest
      .where(employee_id: candidates.map(&:id), request_kind: "create")
      .select("DISTINCT ON (employee_id) employee_id, status")
      .order(:employee_id, id: :desc)
      .each_with_object({}) { |request, statuses| statuses[request.employee_id] = request.status }

    latest.each_with_object({}) do |(employee_id, status), states|
      state = { "pending" => WAITING, "rejected" => NOT_APPROVED }[status]
      states[employee_id] = state if state
    end
  end

  def self.of(employee)
    self.for([ employee ])[employee.id]
  end

  def self.candidate?(employee)
    employee.status == "inactive" && employee.portal_pending_approval?
  end
  private_class_method :candidate?
end
