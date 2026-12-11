# frozen_string_literal: true

module TaxStaffInviteWorkflow
  extend ActiveSupport::Concern

  private

  # Executes the shared Tax-only staff invitation workflow (view-as guard,
  # write-maintenance guard, optional Payroll company guard, atomic user +
  # TaxStaffAccessGrant provisioning, Clerk invitation, and delivery outcome).
  # Returns [result, invitation_delivery] or nil when a guard already rendered.
  def perform_tax_only_invitation!(organization_id:, email:, name:, tax_role:, tax_user_id:, metadata: {}, company_ids: nil)
    if Current.view_as_grant
      render json: {
        error: "Tax staff access grants cannot be managed while viewing as another user.",
        code: "view_as_forbidden"
      }, status: :forbidden
      return nil
    end

    if WriteMaintenance.enabled?
      render_write_maintenance
      return nil
    end

    if Array(company_ids).any?
      render json: {
        error: "Tax-only users cannot be assigned to Payroll companies.",
        code: "tax_only_cannot_have_company_assignments"
      }, status: :unprocessable_entity
      return nil
    end

    normalized_metadata = metadata.respond_to?(:to_h) ? metadata.to_h : {}
    override_seat_limit = respond_to?(:seat_limit_override_requested?, true) && seat_limit_override_requested?
    override_reason = respond_to?(:seat_limit_override_reason, true) ? seat_limit_override_reason : nil
    result = TaxStaffAccess::GrantService.new(actor: current_user, session_claims: @clerk_token_payload).invite_tax_only!(
      organization_id: organization_id,
      email: email,
      name: name,
      tax_role: tax_role,
      tax_user_id: tax_user_id,
      metadata: normalized_metadata,
      override_seat_limit: override_seat_limit,
      override_reason: override_reason
    )
    skip_default_audit_log!

    clerk_result = PayrollInvitation.new.send_invite(
      result.user,
      redirect_url: invitation_redirect_url(result.user),
      actor: current_user,
      ignore_existing: false
    )
    invitation_delivery = invitation_delivery_response(result.user, clerk_result)

    [ result, invitation_delivery ]
  rescue PlatformEntitlements::StaffSeatEnforcer::LimitReached => e
    render_staff_seat_limit_reached(e)
    nil
  end

  # A grant service refusal. A missing fresh second factor gets Clerk's
  # reverification 403 (always second_factor, whatever REQUIRE_MFA says), so
  # the app prompts and retries; anything else its own status and code.
  def render_tax_staff_grant_error(error)
    unless error.is_a?(TaxStaffAccess::GrantService::StepUpRequired)
      return render json: { error: error.message, code: error.code }, status: error.status
    end

    if impersonated_session?
      render json: { error: "Exit Sign in as before managing Tax staff access.", code: "impersonated" }, status: :forbidden
    elsif !MfaPolicy.second_factor_enrolled?(@clerk_token_payload)
      render_enrollment_required(message: "Set up two-step sign-in on your own account before managing Tax staff access.")
    else
      render_reverification_required(level: "second_factor")
    end
  end
end
