# frozen_string_literal: true

module EmployeeW4AssistedActions
  extend ActiveSupport::Concern

  include RecentVerification

  included do
    before_action :set_private_no_store_headers
    before_action :load_assisted_employee!

    rescue_from ModuleSwitch::Off do |error|
      render json: { error: error.message, code: "module_switched_off" }, status: :not_found
    end

    rescue_from W4AssistedSigning::AccessDenied do |error|
      render json: { error: error.message, code: error.code }.compact, status: :forbidden
    end

    rescue_from W4EmployeeEntries::Error do |error|
      render json: { error: error.message, code: error.code }, status: error.status
    end

    rescue_from W4AssistedSigning::CopyUnavailable do |error|
      render json: { error: error.message, code: "w4_copy_unavailable" }, status: :not_found
    end

    rescue_from W4SsnFingerprint::KeyUnavailable do
      render json: {
        error: "Social Security number verification is unavailable. Try again later.",
        code: "w4_fingerprint_unavailable"
      }, status: :service_unavailable
    end
  end

  def eligibility
    render json: {
      data: W4AssistedSigning.eligibility(
        company: current_company,
        employee: @assisted_employee,
        actor: current_user
      )
    }
  end

  def create
    return if require_assisted_write_access!

    W4AssistedSigning.require_assisted_enabled!(current_company)
    verified_ip = AssistedW4ProxyIp.require_verified_ip!(request)
    return if require_facilitator_step_up!

    result = W4AssistedSigning.launch!(
      company: current_company,
      employee: @assisted_employee,
      actor: current_user,
      claims: @clerk_token_payload,
      form_year: params[:form_year].presence || W4FormEdition.offered_on.first&.year,
      assisted_id_type: params[:assisted_id_type],
      attestation_confirmed: affirmative_confirmation?(params[:attestation_confirmed]),
      ip_address: verified_ip || request.remote_ip,
      user_agent: request.user_agent,
      on_company_locked: assisted_write_lock_callback
    )

    skip_default_audit_log!
    AssistedW4Handoff.issue_cookie(response, result.fetch(:launch_grant))
    render json: { data: result }, status: :created
  end

  def copies
    render json: {
      data: {
        copies: W4AssistedSigning.list_copies(
          company: current_company,
          employee: @assisted_employee,
          actor: current_user
        ),
        id_types: EmployeeW4AssistedSession::ID_TYPES.map { |value, label| { value: value, label: label } }
      }
    }
  end

  def in_person_copy
    return if require_assisted_write_access!

    result = W4AssistedSigning.issue_in_person_copy!(
      company: current_company,
      employee: @assisted_employee,
      actor: current_user,
      signature_id: params[:signature_id].presence,
      election_id: params[:election_id].presence,
      assisted_id_type: params[:assisted_id_type],
      id_checked_confirmed: affirmative_confirmation?(params[:id_checked_confirmed]),
      on_company_locked: assisted_write_lock_callback
    )

    skip_default_audit_log!
    set_private_no_store_headers
    send_data result[:bytes],
      filename: result[:filename],
      type: "application/pdf",
      disposition: "attachment"
  end

  private

  def set_private_no_store_headers
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["Pragma"] = "no-cache"
    response.headers["X-Content-Type-Options"] = "nosniff"
  end

  def load_assisted_employee!
    @assisted_employee = Employee.where(company_id: current_company_id).find_by(id: params[:employee_id])
    return if @assisted_employee

    render json: { error: "Employee not found" }, status: :not_found
  end

  def require_assisted_write_access!
    false
  end

  def assisted_write_lock_callback
    nil
  end

  def affirmative_confirmation?(value)
    value == true || (value.is_a?(String) && value.strip.casecmp?("true"))
  end

  def require_facilitator_step_up!
    if W4AssistedSigning.facilitator_second_factor_required?(current_company)
      if impersonated_session?
        render json: { error: "Exit Sign in as before starting assisted W-4 signing." }, status: :forbidden
      elsif !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
        render_enrollment_required
      elsif !MfaPolicy.recently_verified_second_factor?(@clerk_token_payload)
        render_reverification_required(level: "second_factor")
      end
    else
      require_direct_recent_verification!(impersonation_error: "Exit Sign in as before starting assisted W-4 signing.")
    end
    performed?
  end
end
