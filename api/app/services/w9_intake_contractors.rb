# frozen_string_literal: true

# Pre-engagement contractors (onboarding spec v5 §3.1, §8.2, §8.3; v3 §5.2).
#
# A row with w9_intake_pending exists so a W-9 can be requested before a
# contractor is engaged. It is inactive at a zero rate, isn't readiness-gated
# and carries no intake exception (employees_w9_intake_pending_check), so pay,
# readiness, counts and checklists leave it out. Only Engage makes it an
# ordinary contractor; Close intake ends the request and keeps the row.
#
# Every service here locks the company FOR UPDATE (for a client manager, after
# the organization FOR SHARE: OnboardingFormAccess.lock_company!), asks
# OnboardingFormAccess again, then locks the employee FOR UPDATE (the
# EmployeeLinks order).
module W9IntakeContractors
  class Error < StandardError
    attr_reader :field, :code, :details

    def initialize(message, field: :base, code: nil, details: nil)
      super(message)
      @field = field
      @code = code
      @details = details
    end
  end

  class Conflict < Error; end

  # Pay, status and type change on a pre-engagement contractor only through
  # Engage (spec v5 §10.2). Edits to them elsewhere get a clean 422.
  ENGAGE_ONLY_FIELDS = %w[
    status employment_type salary_type pay_rate pay_frequency contractor_pay_type wage_rates termination_date
    effective_on compensation_effective_on compensation_change_reason compensation_historical_correction
    compensation_revision compensation_acknowledged_payroll_ids compensation_wage_rate_edits
  ].freeze
  ENGAGE_FIRST = "Engage this contractor first"

  NOT_INTAKE = "This contractor has already been engaged, or wasn't added for a W-9 request."
  CLOSED = "This W-9 request was closed."

  module_function

  def lock_intake!(company, employee_id)
    employee = Employee.where(company_id: company.id).lock.find_by(id: employee_id)
    raise ActiveRecord::RecordNotFound, "Contractor not found" unless employee
    raise Conflict.new(NOT_INTAKE, code: "not_w9_intake") unless employee.w9_intake_pending?

    employee
  end

  # The submitted fields an edit outside Engage may not change on this row.
  def engage_only_fields(employee, submitted_keys, extra: [])
    return [] unless employee&.w9_intake_pending?

    submitted_keys.map(&:to_s) & (ENGAGE_ONLY_FIELDS + extra.map(&:to_s))
  end

  def engage_first_payload(fields)
    { error: ENGAGE_FIRST, code: "engage_first", details: fields.index_with { [ ENGAGE_FIRST ] } }
  end

  def audit!(actor:, company:, employee:, action:, metadata: {})
    AuditLog.record!(
      user: actor, company_id: company.id, organization_id: company.organization_id,
      action: "w9_intake##{action}", record_type: "Employee", record_id: employee.id,
      subject_name: employee.display_name, event_category: "compliance", metadata: metadata
    )
  end

  # What the contractor's page shows about onboarding (spec v5 §3.1, §8.2,
  # §8.4). It doesn't need digital W-9: Engage works without it.
  def onboarding_state(employee, actor:)
    company = employee.company
    worker = { company_id: company.id, employee_id: employee.id }
    open_request = OnboardingFormRequest.open_requests.w9.where(worker).order(:id).last
    quarantined_at = EmployeeW9ReviewRequest.quarantined.where(worker).maximum(:quarantined_at)
    {
      permissions: OnboardingFormAccess.permissions(actor, company),
      w9_intake: employee.w9_intake_pending? ? {
        pending: true, closed_at: employee.w9_intake_closed_at&.utc&.iso8601, w9_applied: applied_w9?(employee)
      } : nil,
      open_request: open_request && OnboardingFormRequests.serialize(open_request),
      quarantined_at: quarantined_at&.utc&.iso8601
    }
  end

  # The current W-9 decision is a complete W-9, still on file, with a taxpayer
  # ID on the profile. "Applied For" has no TIN yet, and one applied after a
  # complete W-9 replaces it, even though the older TIN stays on the profile.
  def applied_w9?(employee)
    return false unless employee.w9_on_file? && employee.form_1099_tin.present?

    EmployeeW9ReviewRequest.where(company_id: employee.company_id, employee_id: employee.id,
      status: %w[applied applied_for_pending_tin]).order(:reviewed_at, :id).last&.status == "applied"
  end

  def serialize(employee)
    {
      id: employee.id,
      first_name: employee.first_name,
      last_name: employee.last_name,
      business_name: employee.business_name,
      contractor_type: employee.contractor_type,
      email: employee.email,
      w9_intake_pending: employee.w9_intake_pending?,
      w9_intake_closed_at: employee.w9_intake_closed_at&.utc&.iso8601,
      status: employee.status
    }
  end
end
