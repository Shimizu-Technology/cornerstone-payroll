# frozen_string_literal: true

# Current for the employee portal controllers, which don't inherit
# ApplicationController: reset after every request, request details always,
# and the signed-in user and actor once one is known.
module EmployeePortalRequestContext
  extend ActiveSupport::Concern

  included do
    around_action :reset_employee_portal_context, prepend: true
  end

  private

  def reset_employee_portal_context
    Current.request_id = request.request_id
    Current.ip_address = request.remote_ip
    Current.user_agent = request.user_agent
    yield
  ensure
    Current.finish_action
  end

  def set_current_employee_user(user)
    Current.user = user
    Current.actor = AuditActor.for_user(user)
    Current.organization_id = user.organization_id
  end

  # Same Clerk checks as the link-scoped controller; nil on any failure.
  def verified_employee_portal_user
    token = request.headers["Authorization"].to_s[/\ABearer (\S+)\z/, 1]
    return unless token

    @clerk_token_payload = verify_employee_portal_token(token)
    Current.clerk_sign_in_as = ClerkSignInAs.from_verified_token(@clerk_token_payload)
    if @clerk_token_payload && TaxPortalOriginRegistry.portal_origin?(@clerk_token_payload["azp"])
      @tax_portal_origin_forbidden = true
      return
    end

    subject = @clerk_token_payload&.fetch("sub", nil)
    return unless subject.is_a?(String) && subject.present? && !subject.start_with?("pending_")

    user = User.find_by(clerk_id: subject)
    if user&.website_editor?
      @website_editor_forbidden = true
      return
    end
    if user&.tax_client?
      @tax_client_forbidden = true
      @tax_client_denied_user = user
      return
    end
    return unless user && StagingOutboundPolicy.tester?(user_id: user.id, email: user.email, id: subject)
    # Refuse Clerk-impersonated (act claim) sessions across all Employee Portal
    # routes for tax_only logins (parity with Tax Practice and /auth/me).
    return if user.tax_only? && @clerk_token_payload&.key?("act")
    # An inactive login this route refuses anyway never costs a Clerk call.
    return unless user.payroll_access_allowed? || reactivating_login?(user)

    # A session from before the login was deactivated or revoked for an assisted
    # W-4 handoff never works again.
    # Take the generation before the global check so a locked action can detect
    # a redemption that slipped in after authentication read this User.
    assisted_fence_generation = user.assisted_session_fence_generation
    session_check = EmployeeLinks::SessionFence.evaluate(user, @clerk_token_payload)
    if session_check.fenced ||
        W4AssistedSigning.facilitator_session_fenced?(user: user, claims: @clerk_token_payload)
      @employee_session_fenced = true
      return
    end

    @verified_assisted_fence_generation = assisted_fence_generation
    @verified_employee_session = session_check
    user
  end

  def verify_employee_portal_token(token)
    ClerkTokenVerifier.new.verify(token)
  end

  def verified_employee_session
    @verified_employee_session
  end

  # True after verified_employee_portal_user refused only because the
  # session predates the login's closure: the person must sign in again.
  def employee_session_fenced?
    @employee_session_fenced == true
  end

  def tax_portal_origin_forbidden?
    @tax_portal_origin_forbidden == true
  end

  def tax_client_forbidden?
    @tax_client_forbidden == true
  end

  def reactivating_login?(user)
    allow_deactivated_employee_login? && user.portal_employee? && !user.active? &&
      user.deactivation_reason == "last_employee_link_closed" &&
      user.invitation_status == "accepted" && user.organization&.active? && EmployeeLinks.demo_login_allowed?(user)
  end

  # Only the rehire reactivation route accepts a deactivated employee-only
  # login, and only to run its one check (EmployeeLinks::Reactivate).
  def allow_deactivated_employee_login?
    false
  end
end
