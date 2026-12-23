# frozen_string_literal: true

# Onboarding slice 2 actions shared by the staff and client namespaces (spec
# v5 §3.1, §4, §8.2): add a pre-engagement contractor, Engage, Close intake,
# Request a W-9 first, list and cancel W-9 requests, and what the signed-in
# person may do.
#
# Every route but onboarding_permissions answers 404 module_switched_off
# while the company's hr.form_requests gate is off, the same answer as before
# these routes existed (test 20). onboarding_permissions answers 200 with
# available: false and every action false, so the Employees page, which asks
# on every load, makes no failing call. The services ask OnboardingFormAccess again under the
# company lock, after the controller's own write-access recheck.
module W9IntakeActions
  extend ActiveSupport::Concern

  included do
    before_action :private_intake_response!
    before_action :require_form_requests_gate!, except: :permissions

    rescue_from OnboardingFormAccess::GateOff do |error|
      render json: { error: error.message, code: "module_switched_off" }, status: :not_found
    end

    rescue_from OnboardingFormAccess::Denied do |error|
      render json: { error: error.message, code: error.code }, status: :forbidden
    end

    rescue_from W9IntakeContractors::Error do |error|
      render json: { error: error.message, code: error.code, details: error.details || { error.field => [ error.message ] } }.compact,
        status: :unprocessable_entity
    end

    # Declared after Error: Rails tries the last matching handler first, and
    # Conflict is an Error.
    rescue_from W9IntakeContractors::Conflict, OnboardingFormRequests::Conflict do |error|
      render json: { error: error.message, code: error.try(:code) }.compact, status: :conflict
    end

    rescue_from ActiveRecord::RecordInvalid do |error|
      render json: { error: error.record.errors.full_messages.to_sentence, details: error.record.errors.to_hash },
        status: :unprocessable_entity
    end

    rescue_from EmployeeCompensationChangeService::Error do |error|
      render json: { error: error.message }, status: :unprocessable_entity
    end

    rescue_from ActiveRecord::RecordNotFound do
      render json: { error: "Not found" }, status: :not_found
    end
  end

  def permissions
    skip_default_audit_log!
    render json: { data: OnboardingFormAccess.permissions(current_user, current_company),
                   available: OnboardingFormAccess.gate_open?(current_company) }
  end

  # The contractor's onboarding state on its own, for when digital W-9 is off
  # and the W-9 overview that carries it answers 404.
  def show
    employee = intake_employee
    skip_default_audit_log!
    render json: { data: W9IntakeContractors.onboarding_state(employee, actor: current_user) }
  end

  def create
    result = W9IntakeContractors::Create.call!(company: current_company, actor: current_user,
      attrs: params.permit(:first_name, :middle_name, :last_name, :business_name, :contractor_type, :email).to_h) do
      revalidate_intake_write_access!(:add_contractor)
    end
    skip_default_audit_log!
    render json: { data: W9IntakeContractors.serialize(result.employee), warnings: result.warnings }, status: :created
  end

  def engage
    result = W9IntakeContractors::Engage.call!(company: current_company, actor: current_user, employee: intake_employee,
      attrs: params.permit(:hire_date, :contractor_pay_type, :pay_rate, :pay_frequency, :tin, :tin_type,
        :override_reason, :address_line1, :address_line2, :city, :state, :zip).to_h) { revalidate_intake_write_access!(:engage) }
    skip_default_audit_log!
    render json: { data: W9IntakeContractors.serialize(result.employee).merge(w9_applied: result.w9_applied) }
  end

  def close
    employee = W9IntakeContractors::Close.call!(company: current_company, actor: current_user, employee: intake_employee) do
      revalidate_intake_write_access!(:close_intake)
    end
    skip_default_audit_log!
    render json: { data: W9IntakeContractors.serialize(employee) }
  end

  def request_w9_first
    result = W9IntakeContractors::RequestW9First.call!(company: current_company, actor: current_user,
      employee: intake_employee, attrs: params.permit(:contractor_type, :business_name).to_h) do
      revalidate_intake_write_access!(:request_w9_first)
    end
    skip_default_audit_log!
    render json: { data: W9IntakeContractors.serialize(result.employee) }
  end

  # Requests for one worker, newest first. Names, contact details and tax IDs
  # stay on the worker's own screens.
  def requests
    employee = intake_employee
    rows = OnboardingFormRequest.where(company_id: current_company.id, employee_id: employee.id).recent_first.limit(20)
    skip_default_audit_log!
    render json: { data: rows.map { |row| OnboardingFormRequests.serialize(row) } }
  end

  def cancel_request
    request = OnboardingFormRequest.where(company_id: current_company.id).find(params[:id])
    cancelled = OnboardingFormRequests.cancel!(request: request, actor: current_user) do
      revalidate_intake_write_access!(:cancel_request)
    end
    skip_default_audit_log!
    render json: { data: OnboardingFormRequests.serialize(cancelled) }
  end

  private

  def private_intake_response!
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
  end

  def require_form_requests_gate!
    return if current_company && OnboardingFormAccess.gate_open?(current_company)

    render json: { error: "Not found", code: "module_switched_off" }, status: :not_found
  end

  def intake_employee
    Employee.where(company_id: current_company.id).find(params[:employee_id])
  end
end
